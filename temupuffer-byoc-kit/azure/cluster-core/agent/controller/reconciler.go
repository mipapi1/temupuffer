// Package controller holds the agent's reconcile loop.
//
// A controller doesn't run a script from top to bottom. Kubernetes calls Reconcile with the name
// of an operation whenever it changes (and again when we ask to be called back), and each call
// looks at where the operation is now and takes the next step:
//
//	spec.approved  status.state        next step
//	-------------  ------------------  ---------------------------------------------------------
//	false          (none)              state = REQUIRES_APPROVAL, wait for the approver
//	true           REQUIRES_APPROVAL   patch the workload, then state = RUNNING
//	true           RUNNING             rolled out? SUCCESS. Too long? FAILED. Else check in 5 s
//	any            SUCCESS / FAILED    nothing, ever again
//
// The order in the second row matters. Patch first, record RUNNING second: if the agent dies
// between the two, the next call patches again, which changes nothing (every patch below sets a
// value, so doing it twice equals doing it once). The other order could record RUNNING, die,
// and then find an untouched workload "rolled out" and report SUCCESS for work never done.
package controller

import (
	"context"
	"fmt"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/tools/record"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/log"

	opsv1 "temupuffer/agent/api/v1alpha1"
)

// target is one workload of the temupuffer chart. The agent can touch these three and nothing
// else (its Role names them too, with resourceNames).
type target struct {
	kind      string // StatefulSet or Deployment
	name      string
	container string
}

var targets = map[string]target{
	"query":   {"StatefulSet", "temupuffer-query", "query"},
	"indexer": {"Deployment", "temupuffer-indexer", "indexer"},
	"console": {"Deployment", "temupuffer-console", "console"},
}

// RestartAnnotation goes on the pod template. Changing any template field makes the controller
// roll the pods; `kubectl rollout restart` does the same with a timestamp. Using the operation's
// name instead of a time keeps the patch repeatable.
const RestartAnnotation = "temupuffer.dev/restarted-by"

const pollEvery = 5 * time.Second

type Reconciler struct {
	client.Client
	Recorder record.EventRecorder
	Registry string        // e.g. crtemupufferwus2.azurecr.io: Upgrade only accepts images from it
	Timeout  time.Duration // how long a rollout may take before the operation is FAILED
}

func (r *Reconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	logger := log.FromContext(ctx)

	var op opsv1.TemuOperation
	if err := r.Get(ctx, req.NamespacedName, &op); err != nil {
		// Deleted since the event was queued: nothing to do.
		return ctrl.Result{}, client.IgnoreNotFound(err)
	}
	if op.Done() {
		return ctrl.Result{}, nil
	}
	t, ok := targets[op.Spec.Target]
	if !ok { // the CRD's enum should make this impossible
		return r.finish(ctx, &op, opsv1.StateFailed, "unknown target "+op.Spec.Target)
	}

	switch {
	case !op.Spec.Approved:
		if op.Status.State == opsv1.StateRequiresApproval {
			return ctrl.Result{}, nil // already waiting; the approval itself will wake us
		}
		op.Status.State = opsv1.StateRequiresApproval
		op.Status.Details = details(&op, t)
		op.Status.Message = "waiting for approval"
		r.Recorder.Event(&op, corev1.EventTypeNormal, "Proposed", op.Status.Details)
		return ctrl.Result{}, r.Status().Update(ctx, &op)

	case op.Status.State != opsv1.StateRunning:
		logger.Info("approved, applying", "operation", op.Spec.Operation, "target", t.name)
		if err := r.apply(ctx, &op, t); err != nil {
			return r.finish(ctx, &op, opsv1.StateFailed, err.Error())
		}
		now := metav1.Now()
		op.Status.State = opsv1.StateRunning
		op.Status.Details = details(&op, t)
		op.Status.StartedAt = &now
		op.Status.Message = "applied; waiting for the rollout"
		r.Recorder.Event(&op, corev1.EventTypeNormal, "Applied", op.Status.Details)
		if err := r.Status().Update(ctx, &op); err != nil {
			return ctrl.Result{}, err
		}
		return ctrl.Result{RequeueAfter: pollEvery}, nil

	default: // RUNNING
		done, progress, err := r.rolledOut(ctx, op.Namespace, t)
		if err != nil {
			return ctrl.Result{}, err // e.g. the API server blinked: try again with backoff
		}
		if done {
			return r.finish(ctx, &op, opsv1.StateSuccess, "rolled out: "+progress)
		}
		if op.Status.StartedAt != nil && time.Since(op.Status.StartedAt.Time) > r.Timeout {
			return r.finish(ctx, &op, opsv1.StateFailed,
				fmt.Sprintf("not rolled out after %s: %s", r.Timeout, progress))
		}
		if op.Status.Message != progress {
			op.Status.Message = progress
			if err := r.Status().Update(ctx, &op); err != nil {
				return ctrl.Result{}, err
			}
		}
		return ctrl.Result{RequeueAfter: pollEvery}, nil
	}
}

// finish records SUCCESS or FAILED. After this, Reconcile never touches the operation again.
func (r *Reconciler) finish(ctx context.Context, op *opsv1.TemuOperation, state, msg string) (ctrl.Result, error) {
	now := metav1.Now()
	op.Status.State = state
	op.Status.Message = msg
	op.Status.FinishedAt = &now
	kind, reason := corev1.EventTypeNormal, "Succeeded"
	if state == opsv1.StateFailed {
		kind, reason = corev1.EventTypeWarning, "Failed"
	}
	r.Recorder.Event(op, kind, reason, msg)
	return ctrl.Result{}, r.Status().Update(ctx, op)
}

// details is the one line kubectl get shows, like turbopuffer's "Restart pods: turbopuffer-query-0*".
func details(op *opsv1.TemuOperation, t target) string {
	switch op.Spec.Operation {
	case opsv1.OpScale:
		return fmt.Sprintf("Scale %s to %d", t.name, *op.Spec.Replicas)
	case opsv1.OpUpgrade:
		img := op.Spec.Image
		if i := strings.Index(img, "@sha256:"); i >= 0 && len(img) >= i+20 {
			img = img[i+8 : i+20] // the first 12 hex digits of the digest
		}
		return fmt.Sprintf("Upgrade %s to %s", t.name, img)
	default:
		return "Restart " + t.name
	}
}

// apply makes the one change the operation asks for, as a patch against the live workload.
func (r *Reconciler) apply(ctx context.Context, op *opsv1.TemuOperation, t target) error {
	obj, tmpl, replicas, err := r.workload(ctx, op.Namespace, t)
	if err != nil {
		return err
	}
	// MergeFrom remembers the object as it is now; Patch then sends only what changed.
	before := client.MergeFrom(obj.DeepCopyObject().(client.Object))

	switch op.Spec.Operation {
	case opsv1.OpRestart:
		if tmpl.Annotations == nil {
			tmpl.Annotations = map[string]string{}
		}
		tmpl.Annotations[RestartAnnotation] = op.Name

	case opsv1.OpScale:
		n := *op.Spec.Replicas
		*replicas = &n

	case opsv1.OpUpgrade:
		// The admission policy (30-image-provenance.yaml) already refuses foreign images for the
		// pods with the data identity. The console doesn't have it, so the agent checks too.
		if !strings.HasPrefix(op.Spec.Image, r.Registry+"/") {
			return fmt.Errorf("image must come from %s", r.Registry)
		}
		found := false
		for i := range tmpl.Spec.Containers {
			if tmpl.Spec.Containers[i].Name == t.container {
				tmpl.Spec.Containers[i].Image = op.Spec.Image
				found = true
			}
		}
		if !found {
			return fmt.Errorf("%s has no container %q", t.name, t.container)
		}

	default:
		return fmt.Errorf("unknown operation %q", op.Spec.Operation)
	}
	return r.Patch(ctx, obj, before)
}

// workload fetches the target and returns pointers into it, so apply can treat a StatefulSet and
// a Deployment the same way: both have a pod template and a replica count.
func (r *Reconciler) workload(ctx context.Context, ns string, t target) (client.Object, *corev1.PodTemplateSpec, **int32, error) {
	key := types.NamespacedName{Namespace: ns, Name: t.name}
	switch t.kind {
	case "StatefulSet":
		var s appsv1.StatefulSet
		if err := r.Get(ctx, key, &s); err != nil {
			return nil, nil, nil, err
		}
		return &s, &s.Spec.Template, &s.Spec.Replicas, nil
	default:
		var d appsv1.Deployment
		if err := r.Get(ctx, key, &d); err != nil {
			return nil, nil, nil, err
		}
		return &d, &d.Spec.Template, &d.Spec.Replicas, nil
	}
}

// rolledOut is `kubectl rollout status` as a function: has the workload's controller seen the
// latest spec, and are all the pods from it up?
func (r *Reconciler) rolledOut(ctx context.Context, ns string, t target) (bool, string, error) {
	key := types.NamespacedName{Namespace: ns, Name: t.name}
	switch t.kind {
	case "StatefulSet":
		var s appsv1.StatefulSet
		if err := r.Get(ctx, key, &s); err != nil {
			return false, "", err
		}
		want := int32(1)
		if s.Spec.Replicas != nil {
			want = *s.Spec.Replicas
		}
		st := s.Status
		msg := fmt.Sprintf("%d/%d updated, %d ready", st.UpdatedReplicas, want, st.ReadyReplicas)
		done := st.ObservedGeneration >= s.Generation &&
			st.Replicas == want && st.ReadyReplicas == want &&
			(want == 0 || (st.UpdatedReplicas == want && st.CurrentRevision == st.UpdateRevision))
		return done, msg, nil
	default:
		var d appsv1.Deployment
		if err := r.Get(ctx, key, &d); err != nil {
			return false, "", err
		}
		want := int32(1)
		if d.Spec.Replicas != nil {
			want = *d.Spec.Replicas
		}
		st := d.Status
		msg := fmt.Sprintf("%d/%d updated, %d available, %d total", st.UpdatedReplicas, want, st.AvailableReplicas, st.Replicas)
		done := st.ObservedGeneration >= d.Generation &&
			st.UpdatedReplicas == want && st.AvailableReplicas == want && st.Replicas == want
		return done, msg, nil
	}
}

// SetupWithManager registers the reconciler: call Reconcile for every TemuOperation that changes.
func (r *Reconciler) SetupWithManager(mgr ctrl.Manager) error {
	return ctrl.NewControllerManagedBy(mgr).
		For(&opsv1.TemuOperation{}).
		Complete(r)
}

// Package v1alpha1 is the Go side of the TemuOperation CRD
// (../../../manifests/00-crd-temuoperations.yaml). The YAML is what the API server checks; these
// structs are how the agent reads and writes the same objects. Keep the two in step by hand.
package v1alpha1

import (
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
)

// GroupVersion is the API group and version in the CRD: temupuffer.dev/v1alpha1.
var GroupVersion = schema.GroupVersion{Group: "temupuffer.dev", Version: "v1alpha1"}

// AddToScheme registers the types, so the client knows that a *TemuOperation is
// apiVersion temupuffer.dev/v1alpha1, kind TemuOperation, and how to decode one.
func AddToScheme(s *runtime.Scheme) error {
	s.AddKnownTypes(GroupVersion, &TemuOperation{}, &TemuOperationList{})
	metav1.AddToGroupVersion(s, GroupVersion)
	return nil
}

// The operations the agent knows. Anything else is refused by the CRD's enum before it's stored.
const (
	OpRestart = "Restart"
	OpScale   = "Scale"
	OpUpgrade = "Upgrade"
)

// The states in status.state.
const (
	StateRequiresApproval = "REQUIRES_APPROVAL"
	StateRunning          = "RUNNING"
	StateSuccess          = "SUCCESS"
	StateFailed           = "FAILED"
)

type TemuOperationSpec struct {
	Operation string `json:"operation"`
	Target    string `json:"target"`
	Replicas  *int32 `json:"replicas,omitempty"` // a pointer: "not set" differs from 0
	Image     string `json:"image,omitempty"`
	Reason    string `json:"reason,omitempty"`
	Approved  bool   `json:"approved,omitempty"`
}

type TemuOperationStatus struct {
	State      string       `json:"state,omitempty"`
	Details    string       `json:"details,omitempty"`
	Message    string       `json:"message,omitempty"`
	StartedAt  *metav1.Time `json:"startedAt,omitempty"`
	FinishedAt *metav1.Time `json:"finishedAt,omitempty"`
}

// TemuOperation is one object of the CRD. TypeMeta + ObjectMeta are what every Kubernetes
// object has (apiVersion, kind, name, namespace, labels, resourceVersion, ...).
type TemuOperation struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	Spec   TemuOperationSpec   `json:"spec"`
	Status TemuOperationStatus `json:"status,omitempty"`
}

// Done is true once the agent has finished with the operation, either way.
func (o *TemuOperation) Done() bool {
	return o.Status.State == StateSuccess || o.Status.State == StateFailed
}

type TemuOperationList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []TemuOperation `json:"items"`
}

package v1alpha1

import "k8s.io/apimachinery/pkg/runtime"

// Every type the client stores in its cache must be a runtime.Object, which means it can copy
// itself (DeepCopyObject). The cache hands out shared objects, so the agent copies before it
// changes one. Projects usually generate this file with controller-gen; with two small types,
// it's written by hand here so you can see what it does. Pointers are the part to get right:
// copying a struct copies the pointer, so both copies would share one *int32 or *metav1.Time.

func (in *TemuOperationSpec) DeepCopyInto(out *TemuOperationSpec) {
	*out = *in
	if in.Replicas != nil {
		r := *in.Replicas
		out.Replicas = &r
	}
}

func (in *TemuOperationStatus) DeepCopyInto(out *TemuOperationStatus) {
	*out = *in
	if in.StartedAt != nil {
		out.StartedAt = in.StartedAt.DeepCopy()
	}
	if in.FinishedAt != nil {
		out.FinishedAt = in.FinishedAt.DeepCopy()
	}
}

func (in *TemuOperation) DeepCopyInto(out *TemuOperation) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ObjectMeta.DeepCopyInto(&out.ObjectMeta)
	in.Spec.DeepCopyInto(&out.Spec)
	in.Status.DeepCopyInto(&out.Status)
}

func (in *TemuOperation) DeepCopy() *TemuOperation {
	if in == nil {
		return nil
	}
	out := new(TemuOperation)
	in.DeepCopyInto(out)
	return out
}

func (in *TemuOperation) DeepCopyObject() runtime.Object { return in.DeepCopy() }

func (in *TemuOperationList) DeepCopyInto(out *TemuOperationList) {
	*out = *in
	out.TypeMeta = in.TypeMeta
	in.ListMeta.DeepCopyInto(&out.ListMeta)
	if in.Items != nil {
		out.Items = make([]TemuOperation, len(in.Items))
		for i := range in.Items {
			in.Items[i].DeepCopyInto(&out.Items[i])
		}
	}
}

func (in *TemuOperationList) DeepCopy() *TemuOperationList {
	if in == nil {
		return nil
	}
	out := new(TemuOperationList)
	in.DeepCopyInto(out)
	return out
}

func (in *TemuOperationList) DeepCopyObject() runtime.Object { return in.DeepCopy() }

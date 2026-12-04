// temupuffer-agent: the in-cluster half of the control plane. It watches TemuOperations in one
// namespace and carries out the approved ones (controller/reconciler.go).
//
//	temupuffer-agent --namespace=temupuffer --registry=<acr>.azurecr.io
//
// Outside a cluster it uses your current kubeconfig, so you can run it on a laptop against kind.
package main

import (
	"flag"
	"os"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	"k8s.io/apimachinery/pkg/runtime"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/healthz"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"

	opsv1 "temupuffer/agent/api/v1alpha1"
	"temupuffer/agent/controller"
)

func main() {
	var namespace, registry string
	var timeout time.Duration
	flag.StringVar(&namespace, "namespace", "temupuffer", "namespace whose TemuOperations to run")
	flag.StringVar(&registry, "registry", "", "the only registry Upgrade accepts, e.g. crtemupufferwus2.azurecr.io")
	flag.DurationVar(&timeout, "rollout-timeout", 15*time.Minute, "FAILED if a rollout takes longer")
	opts := zap.Options{}
	opts.BindFlags(flag.CommandLine)
	flag.Parse()
	ctrl.SetLogger(zap.New(zap.UseFlagOptions(&opts)))
	logger := ctrl.Log.WithName("agent")

	if registry == "" {
		logger.Error(nil, "--registry is required")
		os.Exit(2)
	}

	// The scheme maps Go types to apiVersion/kind: the built-in ones plus ours.
	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = opsv1.AddToScheme(scheme)

	mgr, err := ctrl.NewManager(ctrl.GetConfigOrDie(), ctrl.Options{
		Scheme: scheme,
		// Watch only this namespace. Its Role is in this namespace only; a cluster-wide watch
		// would be refused.
		Cache: cache.Options{DefaultNamespaces: map[string]cache.Config{namespace: {}}},
		// By default the client reads through a cache filled by list+watch. The Role only allows
		// get on the three workloads (by name), so read those straight from the API server.
		Client: client.Options{Cache: &client.CacheOptions{
			DisableFor: []client.Object{&appsv1.StatefulSet{}, &appsv1.Deployment{}},
		}},
		Metrics:                metricsserver.Options{BindAddress: "0"}, // off: nothing scrapes it
		HealthProbeBindAddress: ":8081",
		LeaderElection:         false, // one replica, Recreate (see 30-agent.yaml)
	})
	if err != nil {
		logger.Error(err, "can't create the manager")
		os.Exit(1)
	}

	r := &controller.Reconciler{
		Client:   mgr.GetClient(),
		Recorder: mgr.GetEventRecorderFor("temupuffer-agent"),
		Registry: registry,
		Timeout:  timeout,
	}
	if err := r.SetupWithManager(mgr); err != nil {
		logger.Error(err, "can't set up the controller")
		os.Exit(1)
	}
	_ = mgr.AddHealthzCheck("ping", healthz.Ping)
	_ = mgr.AddReadyzCheck("ping", healthz.Ping)

	logger.Info("watching temuoperations", "namespace", namespace, "registry", registry)
	if err := mgr.Start(ctrl.SetupSignalHandler()); err != nil {
		logger.Error(err, "stopped")
		os.Exit(1)
	}
}

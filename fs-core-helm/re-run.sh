#!/bin/bash

helm uninstall freeswitch -n freeswitch

sleep 5

helm install freeswitch . -n freeswitch -f values-staging.yaml

sleep 5

kubectl get pods -n freeswitch -w | grep fs-core

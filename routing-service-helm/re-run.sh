#!/bin/bash

helm uninstall routing-service -n freeswitch

sleep 5

helm install routing-service . -n freeswitch -f values-staging.yaml

sleep 5

kubectl get pods -n freeswitch -w | grep routing

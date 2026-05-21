#!/bin/bash

echo "uninstall acd-service"
helm uninstall acd-service -n freeswitch

sleep 5

echo "install acd-service"
helm install acd-service . -n freeswitch -f values-staging.yaml

sleep 5
watch -n2 kubectl get pods -n freeswitch

#!/bin/bash 

echo "uninstall kamailio helm package"
helm uninstall kamailio -n kamailio

sleep 5

echo "install kamailio helm package"
helm install kamailio . -n kamailio -f values-staging.yaml

sleep 5

echo "get the running pods kamailio-dmq"
kubectl get pods -n kamailio -w

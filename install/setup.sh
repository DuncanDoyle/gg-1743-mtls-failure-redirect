#!/bin/sh
set -e

# Base URL the mTLS failure redirect points to. Override when the diary listener isn't on port 80.
DIARY_URL="${DIARY_URL:-http://diary.example.com}"

pushd ..

# Certificates: (re)generate when missing, or when they predate options A/B (strict.example.com SAN, expired cert).
if [ ! -f certs/ca.crt ] || [ ! -f certs/expired-client.crt ] \
    || ! openssl x509 -in certs/server.crt -noout -text | grep -q 'DNS:strict.example.com'; then
  ./install/generate-certs.sh
fi

# Deploy the Gateways

# Gateway
kubectl create namespace ingress-gw --dry-run=client -o yaml | kubectl apply -f -

# Server cert for api.example.com, and the CA the Gateway trusts for client certs.
printf "\nDeploy server certificate and client CA ...\n"
kubectl -n ingress-gw create secret tls api-example-com-tls --cert=certs/server.crt --key=certs/server.key --dry-run=client -o yaml | kubectl apply -f -
kubectl -n ingress-gw create configmap client-ca --from-file=ca.crt=certs/ca.crt --dry-run=client -o yaml | kubectl apply -f -

kubectl apply -f gateways/gw-parameters.yaml
kubectl apply -f gateways/gw.yaml

# Policies first, so the routes are never reachable without the client cert check.
printf "\nDeploy option E policies (api.example.com) ...\n"
kubectl apply -f policies/option-e/require-valid-client-cert-trafficpolicy.yaml
sed "s#\${DIARY_URL}#${DIARY_URL}#g" policies/option-e/mtls-failure-redirect-listenerpolicy.yaml | kubectl apply -f -

printf "\nDeploy option A policies (strict.example.com) ...\n"
kubectl apply -f policies/option-a/require-client-cert-trafficpolicy.yaml
sed "s#\${DIARY_URL}#${DIARY_URL}#g" policies/option-a/strict-optional-client-cert-listenerpolicy.yaml | kubectl apply -f -

# Create namespaces if they do not yet exist
kubectl create namespace httpbin --dry-run=client -o yaml | kubectl apply -f -

# Label the default namespace, so the gateway will accept the HTTPRoute from that namespace.
printf "\nLabel default namespace ...\n"
kubectl label namespaces default --overwrite shared-gateway-access="true"

# Deploy the HTTPBin application
printf "\nDeploy HTTPBin application ...\n"
kubectl apply -f apis/httpbin.yaml

# Reference Grants
printf "\nDeploy Reference Grants ...\n"
kubectl apply -f referencegrants/httpbin-ns/default-ns-httproute-service-rg.yaml

# HTTPRoutes
printf "\nDeploy HTTPRoutes ...\n"
kubectl apply -f routes/api-example-com-httproute.yaml
kubectl apply -f routes/strict-example-com-httproute.yaml

# Envoy's diary (the redirect target) and the option B portal page, served by the same nginx.
printf "\nDeploy the diary and portal pages ...\n"
kubectl create namespace diary --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespaces diary --overwrite shared-gateway-access="true"
kubectl -n diary create configmap diary-html --from-file=index.html=apis/diary/index.html --from-file=portal.html=apis/diary/portal.html --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f apis/diary.yaml
kubectl apply -f routes/diary-example-com-httproute.yaml
kubectl apply -f routes/portal-example-com-httproute.yaml

popd

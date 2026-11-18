# Rendered by scripts/deploy.sh with envsubst.
#
# A shared Gateway, set up the way a platform team usually runs one. It is in its own namespace,
# and the Posit charts attach HTTPRoutes to it from the posit namespace via extraObjects
# (see values/*.yaml). GCPBackendPolicy / HealthCheckPolicy also come from the
# charts' extraObjects, since they must sit in the same namespace as the Services.
#
# How the old Ingress pieces map over:
#   Ingress + ingress.class: gce        -> Gateway (gatewayClassName) + one HTTPRoute per product
#   FrontendConfig (HTTP->HTTPS 301)    -> HTTPRoute RequestRedirect filter (when there is an HTTPS listener)
#   BackendConfig (affinity, timeout)   -> GCPBackendPolicy
#   BackendConfig (health check)        -> HealthCheckPolicy
#   ManagedCertificate                  -> NOT supported by the Gateway controller. Use Certificate Manager
#                                          (networking.gke.io/certmap annotation on the Gateway)
#
# INTERNAL only: gatewayClassName gke-l7-rilb (regional internal
# Application Load Balancer, Envoy proxies in the proxy-only subnet) on a regional internal
# address. No public IP. Hostnames (*.${DNS_DOMAIN} from env.sh) come from a Cloud DNS private zone
# visible only inside the VPC. It uses HTTP inside the VPC. For HTTPS, add a Certificate Manager
# regional certificate on the listener.
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${GW_NAMESPACE}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: ${GW_NAME}
  namespace: ${GW_NAMESPACE}
spec:
  gatewayClassName: ${GATEWAY_CLASS}
  addresses:
    - type: NamedAddress
      value: ${GW_IP_NAME}
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      # Only the Posit namespace can attach routes, as a platform team usually allows.
      allowedRoutes:
        namespaces:
          from: Selector
          selector:
            matchLabels:
              kubernetes.io/metadata.name: ${NAMESPACE}

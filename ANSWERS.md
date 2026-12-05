# Answers

## Q1. Migrating ~40 Ingresses from ingress-nginx to Gateway API with no downtime

**Approach:** run the old and new controllers side by side, move traffic one
host at a time, and keep rollback as cheap as changing a DNS record.

**Order:**

1. **Inventory.** Export all 40 Ingresses and group them by the annotations
   they use (rewrites, auth, rate limits, SSL redirect, snippets). Plain
   host/path routing converts easily; annotations are where the risk is.
   Use `ingress2gateway` for a first draft, then review each route by hand.
2. **Install a Gateway API implementation next to ingress-nginx**, with its own
   load-balancer IP. The platform team owns the GatewayClass, the Gateway and
   its TLS listeners; app teams own the HTTPRoutes in their namespaces.
3. **Create HTTPRoutes alongside the existing Ingresses.** Nothing changes for
   users yet. Test each host against the new IP (`curl --resolve`) and compare
   status codes, redirects, headers and timeouts with the old path.
4. **Cut over in waves.** Lower DNS TTLs in advance. Start with low-traffic
   hosts, finish with the critical ones, and watch error rates and latency on
   both controllers. Rollback means pointing DNS back; the old Ingress is still there.
5. **Clean up last:** once ingress-nginx has served no traffic for a while,
   delete the Ingresses, then uninstall it.

**What I expect to break:**

- Annotations with no direct equivalent (snippets, custom auth, rate limiting):
  these need implementation-specific policies or app changes.
- Differences in path matching and rewrite behaviour, default timeouts and body-size limits.
- Client IP and `X-Forwarded-*` headers, which affect logs and allow-lists.
- Certificates, which must move to the Gateway listeners (cert-manager config).
- Dashboards and alerts built on ingress-nginx metrics: rebuild them *before* cutting over.

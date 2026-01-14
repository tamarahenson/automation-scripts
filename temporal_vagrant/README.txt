TEMPORAL STACK README
=====================

This document describes a fully automated local Temporal stack provisioned with
Vagrant, Docker Compose, and Caddy.

OVERVIEW
--------
This stack provides:
- Temporal Server
- Temporal Web UI
- PostgreSQL
- Prometheus
- Grafana
- Caddy reverse proxy with HTTPS

ARCHITECTURE
------------
Browser -> https://192.168.2.12:8088

/               -> Temporal Web UI
/grafana/       -> Grafana
/prometheus/    -> Prometheus

INTERNAL PORTS
--------------
Temporal Web UI : 8080
Grafana         : 3000
Prometheus      : 9090
PostgreSQL      : 5432
Temporal gRPC   : 7233

KEY DESIGN DECISIONS
--------------------
- Services are explicitly subpath-aware:
  - Grafana runs at /grafana
  - Prometheus runs at /prometheus
- Caddy does NOT strip path prefixes
- Multiline Caddyfile syntax only (no inline {} blocks)
- Caddy starts after all upstream services are healthy

ACCESS URLS
-----------
Temporal UI : https://192.168.2.12:8088/
Grafana     : https://192.168.2.12:8088/grafana/
Prometheus  : https://192.168.2.12:8088/prometheus/

Direct (bypass Caddy, for debugging):
Temporal UI : http://192.168.2.12:8080
Grafana     : http://192.168.2.12:3000
Prometheus  : http://192.168.2.12:9090/prometheus

PREREQUISITES
-------------
Host machine must have:
- Vagrant
- VirtualBox (or compatible provider)

Docker is installed automatically inside the VM.

HOW TO RUN
----------
Initial setup:
    vagrant up

Full rebuild:
    vagrant destroy -f
    vagrant up

Re-run provisioning only (if supported):
    vagrant provision

VERIFY HEALTH
-------------
Inside the VM:
    docker ps

If port 8088 is unreachable:
    docker logs temporalstack_caddy_1

If everything works directly but not through 8088:
    Caddy is the issue.

COMMON PITFALLS (READ THIS)
---------------------------
- Do NOT strip /grafana or /prometheus in Caddy
- Do NOT use one-line {} blocks in Caddyfile
- Do NOT restart Caddy before upstreams are healthy
- 404s usually mean subpath mismatch
- Connection refused on 8088 means Caddy crashed or is restarting

FOLDER STRUCTURE
----------------
Vagrantfile
scripts/
  provision-temporal.sh
temporal-stack/
  docker-compose.yml
  Caddyfile
  prometheus.yml
  tls/
    ca.pem
    server.pem
    server.key
  dynamic_config/
    dynamicconfig.yaml

STATUS
------
This stack is stable, repeatable, and production-aligned for local development.
All components are fully automated and require no manual fixes.

END OF FILE

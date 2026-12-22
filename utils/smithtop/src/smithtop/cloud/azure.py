"""Azure adapter: not built yet.

Plan, behind the same CloudAdapter interface:
  pods / workloads / warning_events   AKS cluster endpoint, then the Kubernetes API
                                      with an Entra ID token (Azure Kubernetes Service
                                      RBAC Reader on the namespace).
  pod_usage                           Azure Monitor managed Prometheus or Container
                                      insights (container CPU and working-set memory).
  postgres                            Azure Monitor, Postgres Flexible Server:
                                      active_connections, cpu_percent, storage_percent.
  redis                               Azure Monitor, Azure Cache for Redis:
                                      connectedclients, usedmemorypercentage, percentProcessorTime.
  object_storage                      Azure Monitor, Storage account: UsedCapacity,
                                      Transactions split by ResponseType.
Minimum roles: Monitoring Reader, Azure Kubernetes Service Cluster User Role plus
RBAC Reader on the namespace.
"""

from __future__ import annotations

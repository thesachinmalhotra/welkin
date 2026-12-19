package main

// Timoni bundle root for the Welkin platform. Product configuration is
// rendered through the pinned upstream Flux HelmRelease module.
module: {
	name:    "welkin"
	version: "0.0.0"
}

// Welkin Product — the immutable definition of what a Welkin release IS.
// Component versions, product semantics and defaults live here. Nothing in
// this file is environment-specific or runtime-injectable.
//
// Environment configuration is injected by Flux postBuild substitution.

product: {
	charts: {
			// Chart versions are product inputs. Immutable OCI chart digests are
			// pinned by native Kustomize patches in platform/release/.
		fluxModuleVersion: "2.10.1-1"
		fluxModuleDigest:  "sha256:6a43d7d8a34989ed930c9bba51cf431c4d32aeab4cbcc703bedc5e539d414438"
			openmeterVersion:  "1.0.0-beta.241"
		openmeterRepository: "oci://ghcr.io/openmeterio/helm-charts"
		openmeterChartName: "openmeter"
			collectorVersion:  "1.0.0-beta.241"
		collectorRepository: "oci://ghcr.io/openmeterio/helm-charts"
		collectorChartName: "benthos-collector"
		// Substrate (infra) plane — portable, cloud-agnostic.
			strimziVersion: "0.45.2"
		strimziRepository: "oci://quay.io/strimzi-helm"
		strimziChartName: "strimzi-kafka-operator"
			kyvernoVersion: "3.10.0"
		kyvernoRepository: "oci://ghcr.io/kyverno/charts"
		kyvernoChartName: "kyverno"
	}


	// Archive plane semantics (product defaults, not environment knobs).
	archive: {
		batchCount:  250
		batchPeriod: "15s"
	}

	// Canonical CloudEvent contract version. The runtime enforcement is the
	// collector's inline json_schema (DECISION A); this value is what it pins.
	canonical: {
		specversion: "1.0"
	}
}

// Welkin Runtime — the environment API.
// Answers exactly one question: "how does this Welkin release run HERE?"
// Stable topology is product configuration. External service endpoints are
// Flux substitutions; credentials are supplied as Kubernetes Secrets outside
// the signed product artifact.

runtime: {
	// Trust domains. OpenMeter is an untrusted tenant, confined to its own
	// namespace; Welkin-owned control plane + data plane share welkin-system.
		welkinNamespace:   "welkin-system"
		economicNamespace: "openmeter-system"

	openmeter: {
			url: "http://openmeter-api.openmeter-system.svc.cluster.local"
	}


	// Welkin-owned canonical event bus. Strimzi Kafka, Welkin-owned topic.
	// OpenMeter has NO ACL to this topic (see the native Strimzi resources).
	kafka: {
			bootstrap:        "welkin-kafka-kafka-bootstrap.welkin-system.svc.cluster.local:9093"
			economicBootstrap: "welkin-kafka-kafka-bootstrap.welkin-system.svc.cluster.local:9094"
			topic:            "welkin_canonical"
		// Strimzi User Operator emits a Secret with the same name as the KafkaUser.
			collectorSecret: "welkin-collector-kafka"
		economicSecret:  "welkin-economic-kafka"
			archiveSecret:   "welkin-archive-kafka"
	}

	archive: {
			endpoint:       "${ARCHIVE_S3_ENDPOINT}"
			bucket:         "${ARCHIVE_S3_BUCKET}"
			region:         "${ARCHIVE_S3_REGION}"
			forcePathStyle: true
		}

		clickhouse: {
			address: "${CLICKHOUSE_ADDRESS}"
	}
}

// Canonical meter catalog. Consumed by openmeter.cue via
// helmValues.config.meters. Add meters here; they are applied with the
// platform bundle.
meterCatalog: [{
  slug:          "kubernetes_pod_exec_time"
  description:   "Kubernetes pod exec time"
  eventType:     "kube-pod-exec-time"
  valueProperty: "$.duration_seconds"
  aggregation:   "SUM"
  groupBy: {
    pod_namespace: "$.pod_namespace"
    pod_name:      "$.pod_name"
  }
}]

openmeterKafkaConsumerConfig: {
	brokers:          [runtime.kafka.economicBootstrap]
	securityProtocol: "SASL_SSL"
	saslMechanisms:   "SCRAM-SHA-512"
	saslUsername:     "openmeter-kafka"
	saslPassword:     ""
}

openmeterValues: {
	repository: url: product.charts.openmeterRepository
	chart: {
		name:    product.charts.openmeterChartName
		version: product.charts.openmeterVersion
	}
	sync: {
		targetNamespace: runtime.economicNamespace
		createNamespace: true
		timeout:         15
	}
		helmValuesFrom: [{kind: "ConfigMap", name: "welkin-openmeter-ca-values", valuesKey: "values.yaml"}]
	helmValues: {
			// OpenMeter's chart-bundled stateful dependencies are disabled.
			// Welkin supplies Kafka; PostgreSQL and ClickHouse are external services.
			kafka: {enabled: false}
			clickhouse: {
				enabled: false
				operator: install: false
			}
		svix: {
			enabled: false
		}
		redis: {
			enabled: false
		}
		postgresql: {
			enabled: false
		}
		config: {
				ingest: {
					kafka: {
						broker:           runtime.kafka.economicBootstrap
						securityProtocol: "SASL_SSL"
						saslMechanisms:   "SCRAM-SHA-512"
						saslUsername:     "openmeter-kafka"
						saslPassword:     ""
					}
				}
				sink: {
					kafka: openmeterKafkaConsumerConfig
				}
				balanceWorker: {
					kafka: openmeterKafkaConsumerConfig
				}
				notification: {
					consumer: {
						kafka: openmeterKafkaConsumerConfig
					}
				}
				billing: {
					worker: {
						kafka: openmeterKafkaConsumerConfig
					}
				}
				aggregation: {
					clickhouse: {
						address:  runtime.clickhouse.address
						tls:      true
						database: "openmeter"
						username: "welkin"
						password: ""
					}
				}
			postgres: {
					url:         ""
				autoMigrate: "migration"
			}
			meters: meterCatalog
		}
	}
}

collectorValues: {
	repository: url: product.charts.collectorRepository
	chart: {
		name:    product.charts.collectorChartName
		version: product.charts.collectorVersion
	}
	sync: {
		targetNamespace: runtime.welkinNamespace
		createNamespace: true
	}
	helmValues: {
		// Match upstream quickstart naming so the Service DNS name is
		// openmeter-collector.<namespace>.svc.
		fullnameOverride: "openmeter-collector"
		nameOverride: "openmeter-collector"

		// Expose the event input (container port "http" = 8080) as a Service.
		service: {
			enabled: true
			port:    8080
		}


		// ponytail: chart's rbac.yaml has duplicate `subjects:` key (line 23-24)
		// in the ClusterRoleBinding — Flux's Kustomize post-renderer rejects it
		// while `helm install` silently ignores it. Disable the chart's RBAC and
		// let the ServiceAccount run with namespace-scoped permissions; the
		// http-server preset only needs the Secret, not pod/list.
		rbac: create: false

		// Mount the Strimzi TLS user Secret for the welkin_canonical producer.
		volumes: [{
			name:      "kafka-tls"
			secret: {secretName: runtime.kafka.collectorSecret}
		}]
		volumeMounts: [{
			name:      "kafka-tls"
			mountPath: "/etc/kafka/tls"
			readOnly: true
		}]

		// The chart treats `config` as all-or-nothing (config > configFile >
			// preset), so input, validation and output are composed here,
		// following upstream's documented manual configuration shape.
		//
		// SYNC POLICY: This config mirrors the pinned upstream preset
				// `http-server` from benthos-collector chart v1.0.0-beta.241.
		// Check upstream release notes on every chart version bump.
		config: {
			logger: {
				// `$${...}` survives Flux postBuild substitution for Benthos runtime expansion.
				level:  "$${LOG_LEVEL:DEBUG}"
				format: "$${LOG_FORMAT:json}"
				static_fields: {
					service: "openmeter-collector"
				}
			}

			// ponytail: matches upstream http-server preset shutdown_timeout
			shutdown_timeout: "10s"

			http: {
				enabled:         true
				address:         "0.0.0.0:4195"
				debug_endpoints: false
			}

			input: {
				http_server: {
					address:       "0.0.0.0:8080"
					path:          "/api/v1/events"
					allowed_verbs: ["POST"]
					timeout:       "10s"
					sync_response: {
						status: "$${! meta(\"http_status_code\").or(\"204\") }"
						headers: {
							"Content-Type": "$${! meta(\"content_type\").or(\"application/json\") }"
						}
					}
				}
				processors: [
					{
						metric: {
							type:  "counter"
							name:  "openmeter_event_received"
							value: "1"
						}
					},
					{
						label: "validation"
					// Runtime enforcement of the Welkin-canonical CloudEvent.
					// This inline schema is the single source of validation (no
					// separate spec file to drift from).
						json_schema: {
							schema: "{\"type\":\"object\",\"required\":[\"specversion\",\"id\",\"source\",\"type\",\"time\",\"subject\",\"data\"],\"properties\":{\"specversion\":{\"type\":\"string\",\"const\":\"1.0\"},\"id\":{\"type\":\"string\",\"minLength\":1},\"source\":{\"type\":\"string\",\"minLength\":1},\"type\":{\"type\":\"string\",\"minLength\":1},\"time\":{\"type\":\"string\",\"format\":\"date-time\"},\"subject\":{\"type\":\"string\",\"minLength\":1},\"data\":{\"type\":\"object\"}}}"
						}
					},
					{
					label: "canonical_mapping"
					// DECISION A — Canonicalize ONCE at the Collector boundary.
					// Downstream (OpenMeter, Archive) never re-translates. Pins
					// specversion to the product contract so producers can't drift.
					mapping: """
						root.specversion = "\(product.canonical.specversion)"
						root.source = this.source
						root.subject = this.subject
						root.type = this.type
						root.time = this.time
						root.id = this.id
						root.data = this.data
						"""
					},
					{
						catch: [{
							log: {
								level:          "ERROR"
								message:        "schema validation failed due to: $${!error()}"
								fields_mapping: "root = this"
							}
						}, {
							mapping: """
								meta http_status_code = "400"
								meta content_type = "application/problem+json"

								root = {
									"type": "about:blank",
									"title": "Bad Request",
									"status": 400,
									"detail": "invalid event: %s".format(error()),
								}
								"""
						}, {
							sync_response: {}
						}, {
							mapping: "root = deleted()"
						}]
					},
					{
						mapping: """
							meta http_status_code = "204"
							"""
					},
				]
			}

			// Kafka is the only durable acceptance boundary. The sync response
			// is a protocol reply, not a second processing plane.
			output: {
				broker: {
					pattern: "fan_out"
					outputs: [{
						redpanda: {
							seed_brokers: [runtime.kafka.bootstrap]
							topic: runtime.kafka.topic
							idempotent_write: true
							allow_auto_topic_creation: false
							tls: {
								enabled: true
								root_cas_file: "/etc/kafka/tls/ca.crt"
									client_certs: [{
										cert_file: "/etc/kafka/tls/user.crt"
										key_file: "/etc/kafka/tls/user.key"
									}]
							}
								acks: "all"
							metadata_max_age: "1m"
							batching: {
								count: 100
								period: "1s"
								processors: [{
									metric: {
										type: "counter"
										name: "welkin_canonical_events_produced"
										value: "1"
									}
								}]
							}
						}
					}, {
						sync_response: {}
					}]
				}
			}
			metrics: {
				prometheus: {
					add_process_metrics: true
				}
			}
		}
	}
}

// Independent consumers share only the durable canonical topic. OpenMeter
// retains ownership of economic semantics; Connect only transports events.
economicValues: {
	repository: url: product.charts.collectorRepository
	chart: {
		name:    product.charts.collectorChartName
		version: product.charts.collectorVersion
	}
	sync: {
		targetNamespace: runtime.welkinNamespace
		createNamespace: true
	}
	helmValues: {
		fullnameOverride: "welkin-economic"
		nameOverride: "welkin-economic"
		service: enabled: false
		rbac: create: false
		envFrom: [{secretRef: {name: "welkin-openmeter-token"}}]
		volumes: [{
			name:      "kafka-tls"
			secret: {secretName: runtime.kafka.economicSecret}
		}]
		volumeMounts: [{
			name:      "kafka-tls"
			mountPath: "/etc/kafka/tls"
			readOnly: true
		}]
		config: {
			logger: {
				level:  "$${LOG_LEVEL:DEBUG}"
				format: "$${LOG_FORMAT:json}"
				static_fields: {service: "welkin-economic"}
			}
			shutdown_timeout: "10s"
			input: {
								redpanda: {
					seed_brokers: [runtime.kafka.bootstrap]
					topics:       [runtime.kafka.topic]
						consumer_group: "welkin-economic"
					// First install assumes an empty canonical topic; live cutovers
					// must seed this group's offset at the cutover boundary.
						start_offset:   "earliest"
						session_timeout: "60s"
						heartbeat_interval: "3s"
						rebalance_timeout: "60s"
					tls: {
						enabled:           true
						root_cas_file:     "/etc/kafka/tls/ca.crt"
							client_certs: [{
								cert_file: "/etc/kafka/tls/user.crt"
								key_file: "/etc/kafka/tls/user.key"
							}]
					}
				}
			}
			output: {
				openmeter: {
					url:   runtime.openmeter.url
					token: "$${OPENMETER_API_KEY}"
					max_in_flight: 10
					batching: {count: 100, period: "1s"}
				}
			}
			metrics: {prometheus: {add_process_metrics: true}}
		}
	}
}

// Archive is a separate consumer group and retains its own retry/offset fate.
archiveValues: {
	repository: url: product.charts.collectorRepository
	chart: {
		name:    product.charts.collectorChartName
		version: product.charts.collectorVersion
	}
	sync: {
		targetNamespace: runtime.welkinNamespace
		createNamespace: true
	}
	helmValues: {
		fullnameOverride: "welkin-archive"
		nameOverride: "welkin-archive"

			// S3 credentials are supplied by a runtime Secret, outside the artifact.
		envFrom: [{secretRef: {name: "welkin-archive-s3"}}]




		// Archive runs read-only on its topic; no cluster RBAC needed.
		rbac: create: false

		// Strimzi TLS user Secret for the welkin_canonical consumer.
		volumes: [{
			name:      "kafka-tls"
			secret: {secretName: runtime.kafka.archiveSecret}
		}]
		volumeMounts: [{
			name:      "kafka-tls"
			mountPath: "/etc/kafka/tls"
			readOnly: true
		}]

		config: {
			logger: {
				level:  "$${LOG_LEVEL:DEBUG}"
				format: "$${LOG_FORMAT:json}"
				static_fields: {service: "welkin-archive"}
			}
			shutdown_timeout: "10s"

			http: {enabled: false}

			input: {
							redpanda: {
					seed_brokers: [runtime.kafka.bootstrap]
					topics:       [runtime.kafka.topic]
						consumer_group: "welkin-archive"
						start_offset:   "earliest"
						session_timeout: "60s"
						heartbeat_interval: "3s"
						rebalance_timeout: "60s"
					tls: {
						enabled:           true
						root_cas_file:     "/etc/kafka/tls/ca.crt"
							client_certs: [{
								cert_file: "/etc/kafka/tls/user.crt"
								key_file: "/etc/kafka/tls/user.key"
							}]
					}
				}
				processors: [
					{
						metric: {
							type:  "counter"
							name:  "welkin_archive_events_consumed"
							value: "1"
						}
					},
				]
			}

			// Archive durability: no drop_on — S3 failure backpressures and
			// retries via Kafka consumer-group offset. The record stays in the
			// topic until the object is durably persisted.
			output: {
				aws_s3: {
					bucket:                runtime.archive.bucket
					path:                  "events/$${!timestamp_unix()}-$${!uuid_v4()}.parquet"
					endpoint:              runtime.archive.endpoint
					force_path_style_urls: runtime.archive.forcePathStyle
					region:                runtime.archive.region
					credentials: {
						// Injected from the `welkin-archive-s3` Secret via envFrom.
						id:     "$${ARCHIVE_ACCESS_KEY_ID}"
						secret: "$${ARCHIVE_SECRET_ACCESS_KEY}"
					}
					max_in_flight: 1
					batching: {
						count:  product.archive.batchCount
						period: product.archive.batchPeriod
						processors: [{
							parquet_encode: {
								schema: [
									{name: "id",          type: "UTF8"},
									{name: "specversion", type: "UTF8"},
									{name: "type",        type: "UTF8"},
									{name: "source",      type: "UTF8"},
									{name: "time",        type: "TIMESTAMP"},
									{name: "subject",     type: "UTF8"},
									{name: "data",        type: "BYTE_ARRAY"},
								]
								default_compression:   "zstd"
								default_timestamp_unit: "MICROSECOND"
							}
						}]
					}
				}
			}

			metrics: {
				prometheus: {
					add_process_metrics: true
				}
			}
		}
	}
}

// Kyverno — policy-as-code admission controller (YAML-native, no Rego).
// Enforces the "enemy" guardrails as reviewable, GitOps-synced policy:
//   - workload-scoped default-deny is enforced by Cilium
//   - force automountServiceAccountToken: false
//   - enforce Pod Security Standards (restricted-lite)
//   - block ClusterRoleBindings outside platform namespaces (no OpenMeter
//     escalation to read Welkin secrets)
//   - verify image signatures (cosign) — Audit first, then Enforce
kyvernoValues: {
	repository: url: product.charts.kyvernoRepository
	chart: {
		name:    product.charts.kyvernoChartName
		version: product.charts.kyvernoVersion
	}
	sync: {
		targetNamespace: "kyverno"
		createNamespace: true
		timeout:         15
	}
	helmValues: {
		// The new policies.kyverno.io API is required by the platform policies.
		crds: {install: true}
	}
}

// Strimzi — Apache Kafka on Kubernetes, Welkin-owned. Hosts the canonical
// archive topic and the separately ACL-scoped OpenMeter internal topics.
strimziValues: {
	repository: url: product.charts.strimziRepository
	chart: {
		name:    product.charts.strimziChartName
		version: product.charts.strimziVersion
	}
	sync: {
		targetNamespace: runtime.welkinNamespace
		createNamespace: true
		timeout:         15
	}
}

// Welkin platform bundle. Renders Flux HelmReleases through the pinned
// upstream module. Native Kubernetes resources are composed by Kustomize.
// CI publishes the complete, secret-free release tree as a signed OCI artifact.
//
// Trust domains:
//   welkin-system    — collector, archive, Strimzi (Welkin-owned)
//   openmeter-system — OpenMeter (untrusted economic tenant)
//   kube-system      — Cilium bootstrap (CNI)
//   kyverno          — kyverno (policy)
// External dependencies: PostgreSQL, ClickHouse and S3-compatible object storage.
//
// Bootstrap order: Cilium (CNI) -> Flux -> Kyverno -> Strimzi/Kafka ->
// OpenMeter -> Collector -> Archive. External stateful services are provisioned
// independently and supplied through runtime configuration and Secrets.

bundle: {
	apiVersion: "v1alpha1"
	name:       "welkin"
	instances: {

		kyverno: {
			module: {
				url:     "oci://ghcr.io/stefanprodan/modules/flux-helm-release"
				version: product.charts.fluxModuleVersion
				digest:  product.charts.fluxModuleDigest
			}
			namespace: "kyverno"
			values:    kyvernoValues
		}

		strimzi: {
			module: {
				url:     "oci://ghcr.io/stefanprodan/modules/flux-helm-release"
				version: product.charts.fluxModuleVersion
				digest:  product.charts.fluxModuleDigest
			}
			namespace: runtime.welkinNamespace
			values:    strimziValues
		}

		openmeter: {
			module: {
				url:     "oci://ghcr.io/stefanprodan/modules/flux-helm-release"
				version: product.charts.fluxModuleVersion
				digest:  product.charts.fluxModuleDigest
			}
			namespace: runtime.economicNamespace
				values: openmeterValues & {
					dependsOn: [{name: "strimzi", namespace: runtime.welkinNamespace}]
				}
		}

		collector: {
			module: {
				url:     "oci://ghcr.io/stefanprodan/modules/flux-helm-release"
				version: product.charts.fluxModuleVersion
				digest:  product.charts.fluxModuleDigest
			}
			namespace: runtime.welkinNamespace
				values: collectorValues & {
					dependsOn: [{name: "strimzi", namespace: runtime.welkinNamespace}]
				}
			}

			economic: {
				module: {
					url:     "oci://ghcr.io/stefanprodan/modules/flux-helm-release"
					version: product.charts.fluxModuleVersion
					digest:  product.charts.fluxModuleDigest
				}
				namespace: runtime.welkinNamespace
				values: economicValues & {
					dependsOn: [{name: "openmeter", namespace: runtime.economicNamespace}, {name: "strimzi", namespace: runtime.welkinNamespace}]
				}
		}

		archive: {
			module: {
				url:     "oci://ghcr.io/stefanprodan/modules/flux-helm-release"
				version: product.charts.fluxModuleVersion
				digest:  product.charts.fluxModuleDigest
			}
			namespace: runtime.welkinNamespace
				values: archiveValues & {
					dependsOn: [{name: "strimzi", namespace: runtime.welkinNamespace}]
				}
		}

	}
}

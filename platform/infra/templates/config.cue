package templates

import "list"

#Config: {
	kubeVersion!:   string
	moduleVersion!: string
	metadata: {
		name:      string
		namespace: string
	}
	mode: *"foundation" | "strimzi"
}

#Instance: {
	config: #Config
	objects: {
		foundation: list.Concat([namespaces, kyvernoPolicies, ciliumBase, ciliumDefaultDeny, ciliumWorkload])
		strimzi:    list.Concat([kafka, kafkaUsers])
	}[config.mode]
	tests: {}
}
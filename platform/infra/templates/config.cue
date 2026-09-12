package templates

import "list"

#Config: {
	kubeVersion!:   string
	moduleVersion!: string
	metadata: {
		name:      string
		namespace: string
	}
}

#Instance: {
	config: #Config
	objects: list.Concat([namespaces, kafka, kafkaUsers, kyvernoPolicies, ciliumBase, ciliumDefaultDeny, ciliumWorkload])
	tests: {}
}

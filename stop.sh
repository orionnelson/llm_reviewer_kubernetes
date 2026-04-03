RELEASE_NAME="${RELEASE_NAME:-llms2}"
kubectl delete namespace ${RELEASE_NAME}
kubectl delete pv ${RELEASE_NAME}-coder-models-pv ${RELEASE_NAME}-local-deep-research-data-pv

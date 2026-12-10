#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

CONFIG="${SHARED_DIR}/install-config.yaml"

if [[ ! -f "${CONFIG}" ]]; then
  echo "${CONFIG} does not exist"
  exit 1
fi

credentials_mode=$(yq-go r "${CONFIG}" credentialsMode)
if [[ "${credentials_mode}" != "Manual" ]]; then
  echo "credentialsMode must be Manual, got '${credentials_mode}'"
  exit 1
fi

vcenter_count=$(yq-go r -j "${CONFIG}" 'platform.vsphere.vcenters' | jq 'length')
if [[ -z "${vcenter_count}" || "${vcenter_count}" -eq 0 ]]; then
  echo "platform.vsphere.vcenters is missing or empty"
  exit 1
fi

SA_KUBECONFIG=${SA_KUBECONFIG:-/var/run/vault/vsphere-ibmcloud-ci/vsphere-capacity-manager-kubeconfig}
pool_json=$(mktemp)
patch=$(mktemp)
trap 'rm -f "${pool_json}" "${patch}"' EXIT
oc get pools.vspherecapacitymanager.splat.io \
  --kubeconfig "${SA_KUBECONFIG}" \
  -n vsphere-infra-helpers -o json >"${pool_json}"

# Processes the whole platform.vsphere.vcenters array, not just index 0: a
# patch that only carried vcenters[0] would, via "yq-go m -x" (no -a), replace
# the entire array and silently drop every other vCenter in a multi-vCenter
# (zones) install-config.
updated_vcenters="[]"
for ((i = 0; i < vcenter_count; i++)); do
  base_vcenter=$(yq-go r -j "${CONFIG}" "platform.vsphere.vcenters[${i}]")

  vsphere_url=$(jq -r '.server // empty' <<<"${base_vcenter}")
  if [[ -z "${vsphere_url}" ]]; then
    echo "platform.vsphere.vcenters[${i}].server is missing"
    exit 1
  fi

  VCENTER_AUTH_JSON_PATH=$(jq -r --arg VCENTER "${vsphere_url}" \
    'first(.items[] | select(.spec.server == $VCENTER) | .metadata.annotations["ci-auth-path-json"] // empty)' \
    <"${pool_json}")
  if [[ -z "${VCENTER_AUTH_JSON_PATH}" || ! -f "${VCENTER_AUTH_JSON_PATH}" ]]; then
    echo "vCenter authentication configuration was not found for ${vsphere_url}"
    exit 1
  fi

  component_credentials=$(jq -r --arg VCENTER "${vsphere_url}" \
    '.vcenters[$VCENTER].componentCredentials // empty' \
    "${VCENTER_AUTH_JSON_PATH}")
  if [[ -z "${component_credentials}" || "${component_credentials}" == "null" ]]; then
    echo "componentCredentials for ${vsphere_url} were not found in ${VCENTER_AUTH_JSON_PATH}"
    exit 1
  fi

  for role in machineManagement machineConfigOperator storage cloudControllerManager vsphereProblemDetector; do
    user=$(jq -r --arg ROLE "${role}" '.[$ROLE].user // empty' <<<"${component_credentials}")
    password=$(jq -r --arg ROLE "${role}" '.[$ROLE].password // empty' <<<"${component_credentials}")
    if [[ -z "${user}" || -z "${password}" ]]; then
      echo "componentCredentials.${role} is missing a user or password for ${vsphere_url}"
      exit 1
    fi
  done

  # installer is optional, but a partial entry is rejected rather than silently dropped.
  installer_user=$(jq -r '.installer.user // empty' <<<"${component_credentials}")
  installer_password=$(jq -r '.installer.password // empty' <<<"${component_credentials}")
  if [[ -n "${installer_user}" || -n "${installer_password}" ]] && [[ -z "${installer_user}" || -z "${installer_password}" ]]; then
    echo "componentCredentials.installer is missing a user or password for ${vsphere_url}"
    exit 1
  fi

  vcenter=$(jq -n \
    --argjson base "${base_vcenter}" \
    --argjson component_credentials "${component_credentials}" \
    '$base
     | del(.user, .password)
     | .componentCredentials = (
         {
           machineManagement: $component_credentials.machineManagement,
           machineConfigOperator: $component_credentials.machineConfigOperator,
           storage: $component_credentials.storage,
           cloudControllerManager: $component_credentials.cloudControllerManager,
           vsphereProblemDetector: $component_credentials.vsphereProblemDetector
         }
         + (if $component_credentials.installer then {installer: $component_credentials.installer} else {} end)
       )')

  updated_vcenters=$(jq -c --argjson vcenter "${vcenter}" '. + [$vcenter]' <<<"${updated_vcenters}")
  echo "Resolved component-scoped credentials for ${vsphere_url}"
done

jq -n --argjson vcenters "${updated_vcenters}" \
  '{platform: {vsphere: {credentialType: "component-scoped", vcenters: $vcenters}}}' >"${patch}"
# Delete the global credentials from every existing entry first: the patch
# above already carries the full, updated vcenters array, but doing this
# removes any ambiguity about whether the merge replaces the array wholesale
# or merges it index-by-index.
for ((i = 0; i < vcenter_count; i++)); do
  yq-go d -i "${CONFIG}" "platform.vsphere.vcenters[${i}].user"
  yq-go d -i "${CONFIG}" "platform.vsphere.vcenters[${i}].password"
done
yq-go m -x -i "${CONFIG}" "${patch}"

echo "Configured component-scoped vCenter accounts for Manual credentials mode across ${vcenter_count} vCenter(s)"

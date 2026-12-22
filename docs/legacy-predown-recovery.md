# Recover a partial legacy predown

Other assignments may have been deleted before predown returned exit 1. The
tracked lists can still contain those IDs, and a retry can fail again when it
attempts to delete them. Keep the original lists and warnings in the private
teardown record.

1. From the Automation project directory, confirm that the same azd
   environment is selected as the default by checking `azd env list`. Verify its
   tenant, subscription, resource group, and managed identity against the
   setup record. Legacy predown uses the same environment values for preflight
   and cleanup. Keep the selected environment stable for the rest of
   `azd down`.
2. Using authorized read-only Azure or Entra access, verify the exact IDs in the
   affected lists, including any already removed in the partial pass. Record
   the provider readback privately. Bind Azure RBAC to the full assignment ID
   and subscription, Teams Reader to the directory assignment ID and tenant,
   and Exchange app-role assignments to the assignment ID and Automation
   managed identity in the correct tenant. A failed DELETE, including a 404,
   or a read without verified visibility leaves absence unconfirmed.
3. For each affected key, read the current list with
   `azd env get-value <key> -e <environment>`. The keys are
   `AZURE_ROLE_ASSIGNMENT_IDS`, `TEAMS_READER_ROLE_ASSIGNMENT_IDS`, and
   `EXO_APPROLE_ASSIGNMENT_IDS`. If a reviewed edit is needed, remove only the
   IDs proven absent and keep every other ID in the same list. Save the
   resulting JSON array with
   `azd env set <key> '<updated-json-array>' -e <environment>`.
   Use `[]` only when every original ID in the list was proven absent. Read the
   key back and confirm only the reviewed entries changed.
4. Resolve any uncertainty before retrying teardown in the same environment.
   Still-present IDs stay tracked for the existing teardown path. Predown
   itself makes no edits to the lists. A new invocation checks a fresh snapshot
   of the selected environment. A successful retry reports the
   outcome of that invocation. Use provider readback to establish absence.

[Azure Developer CLI reference](https://learn.microsoft.com/en-us/azure/developer/azure-developer-cli/reference)

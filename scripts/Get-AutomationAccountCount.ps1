function Get-MaesterAutomationAccountCount {
  param(
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9-]+\z')][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$Location
  )

  # This provider endpoint covers the selected subscription regardless of
  # configured Azure CLI resource-group or location defaults.
  $resourceType = 'Microsoft.Automation/automationAccounts'
  $collectionPath = "/subscriptions/$SubscriptionId/providers/$resourceType"
  $apiQuery = 'api-version=2024-10-23'
  $pageUri = [uri]"https://management.azure.com${collectionPath}?$apiQuery"
  $resourceIdPattern = '\A/subscriptions/{0}/resourceGroups/[^/\s]+/providers/{1}/[^/\s]+\z' -f
    [regex]::Escape($SubscriptionId), [regex]::Escape($resourceType)
  $visitedPages = [Collections.Generic.HashSet[uri]]::new()
  $accountIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $count = 0

  while ($pageUri) {
    if (-not $visitedPages.Add($pageUri)) {
      throw 'Automation account inventory contained a repeated continuation.'
    }
    if ($visitedPages.Count -gt 1000) {
      throw 'Automation account inventory exceeded the continuation limit.'
    }
    $json = & az rest --method GET --uri $pageUri.OriginalString --subscription $SubscriptionId -o json --only-show-errors 2>$null
    $inventory = $json -join "`n"
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($inventory)) {
      throw 'Could not read Automation account inventory. Resolve the Azure CLI error before provisioning.'
    }

    try {
      $page = ConvertFrom-Json -InputObject $inventory -AsHashtable -NoEnumerate -ErrorAction Stop
    }
    catch {
      throw 'Automation account inventory did not contain a value array.'
    }
    if ($page -isnot [Collections.IDictionary] -or $page['value'] -isnot [Collections.IList]) {
      throw 'Automation account inventory did not contain a value array.'
    }

    foreach ($account in $page['value']) {
      if ($account -isnot [Collections.IDictionary] -or
          $account['type'] -isnot [string] -or
          -not $account['type'].Equals($resourceType, [StringComparison]::OrdinalIgnoreCase) -or
          $account['id'] -isnot [string] -or $account['id'] -inotmatch $resourceIdPattern -or
          $account['location'] -isnot [string] -or [string]::IsNullOrWhiteSpace($account['location'])) {
        throw 'Automation account inventory contained an unexpected resource.'
      }
      if (-not $accountIds.Add($account['id'])) {
        throw 'Automation account inventory contained a duplicate resource.'
      }
      if ($account['location'] -ieq $Location) { $count++ }
    }

    $nextLink = $page['nextLink']
    $pageUri = $null
    if ($null -eq $nextLink -or ($nextLink -is [string] -and $nextLink.Length -eq 0)) { break }

    if ($nextLink -isnot [string] -or
        -not [uri]::TryCreate($nextLink, [UriKind]::Absolute, [ref]$pageUri) -or
        -not $pageUri.IsWellFormedOriginalString() -or
        $pageUri.Scheme -cne 'https' -or
        -not $pageUri.Host.Equals('management.azure.com', [StringComparison]::OrdinalIgnoreCase) -or
        $pageUri.Port -ne 443 -or $pageUri.UserInfo -or $pageUri.Fragment -or
        -not $pageUri.AbsolutePath.Equals($collectionPath, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Automation account inventory returned an invalid continuation.'
    }

    # Permit only the pinned API version and one provider paging parameter.
    $queryParts = $pageUri.Query.TrimStart('?').Split('&')
    $pagingParts = @($queryParts | Where-Object { -not $_.Equals($apiQuery, [StringComparison]::OrdinalIgnoreCase) })
    if ($queryParts.Count -ne 2 -or $pagingParts.Count -ne 1 -or
        $pagingParts[0] -inotmatch '\A(?:\$|%24)?(?:skip=[0-9]+|skiptoken=[^&;\s]+)\z') {
      throw 'Automation account inventory returned an invalid continuation.'
    }
  }

  $count
}

#Requires -Version 7.0
# Cumulative regression against the already installed local API.
# No schema install, fixture commits, or remote connection settings.
$ErrorActionPreference = 'Stop'
$env:PGCLIENTENCODING = 'UTF8'
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $OutputEncoding
if ($env:PGSERVICE -or $env:PGHOSTADDR) {
    throw 'Remove PGSERVICE and PGHOSTADDR for this local run.'
}

$tests = Get-ChildItem -LiteralPath $PSScriptRoot -Filter '0??_*.sql' -File | Sort-Object Name
$latest = 25
if ($tests.Count -ne $latest) { throw 'Expected suites 001 through 025.' }
$blocks = 0
$parts = foreach ($number in 1..$latest) {
    $file = $tests[$number-1]
    if (-not $file.Name.StartsWith(('{0:D3}_' -f $number))) { throw "Missing suite $number" }
    $body = (Get-Content -Raw -LiteralPath $file.FullName -Encoding utf8).Replace("`r`n", "`n")
    # Suite 001 normally rolls back its own transaction. Use a savepoint
    # instead, so no test can commit the outer transaction.
    if ($number -eq 1) { $body = $body -creplace '(?m)^(BEGIN|ROLLBACK);$', '' }
    if ($body -match '(?im)^\s*(BEGIN|COMMIT|ROLLBACK|END TRANSACTION)\s*;|^\s*\\') {
        throw "Unexpected transaction or client command in $file"
    }
    if ($number -lt $latest) {
        # Same version assertion adjustments as parallel.sh.
        $body = $body -creplace '(api_version FROM cairn\.(start_context|instant_start)\))<>(2[0-4]|1[0-9]|[2-9])', '${1}<>25'
        $body = $body -creplace '(api_version FROM cairn\.(start_context|instant_start)\)) IS DISTINCT FROM (7|22|23|24)', '${1} IS DISTINCT FROM 25'
    }
    $blocks += [regex]::Matches($body, '(?im)^DO \$\$').Count
    "SAVEPOINT fixture;`n$body`nROLLBACK TO fixture;`nRELEASE fixture;"
}

$guard = @'
BEGIN;
DO $$
BEGIN
  IF current_database()<>'cairn_dev' OR inet_server_addr() IS NULL
    OR inet_server_addr() NOT IN ('127.0.0.1'::inet,'::1'::inet)
    OR (SELECT api_version FROM cairn.instant_start) IS DISTINCT FROM 25 THEN
    RAISE EXCEPTION 'expected local cairn_dev on API 25';
  END IF;
END $$;
'@
$sql = $guard + "`n" + ($parts -join "`n") + "`nROLLBACK;`nSELECT 'rollback complete';"
$result = $sql | psql -h localhost -p 5432 -U codex -d cairn_dev -X -w -qAt -v ON_ERROR_STOP=1
$exitCode = $LASTEXITCODE
if ($exitCode -ne 0) { throw "psql failed with exit code $exitCode" }
if (($result | Select-Object -Last 1) -ne 'rollback complete') { throw 'Missing completion marker.' }
"Passed $($tests.Count) suites ($blocks blocks) against local API $latest. Rolled back test data."

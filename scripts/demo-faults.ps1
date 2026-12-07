param(
    [switch]$PauseBetween,
    [switch]$Generated,
    [ValidateRange(1, 30)][int]$StabilityRuns = 3
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$maven = Join-Path $root '.tools/apache-maven-3.9.11/bin/mvn.cmd'
if (!(Test-Path $maven)) { $maven = (Get-Command mvn.cmd -ErrorAction Stop).Source }
$workingRoot = $root
$testClass = 'OrderIntegrationTest'
$mavenArgs = @('-B','-o', '-Dmaven.repo.local=.tools/repository')
if ($Generated) {
    $testClass = 'GeneratedOrderIntegrationTest'
    $directoryName = 'generated-evaluation-' + [Guid]::NewGuid().ToString('N')
    $workingRoot = Join-Path (Join-Path $root '.tools') $directoryName
    New-Item -ItemType Directory -Path $workingRoot -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $root 'pom.xml') -Destination $workingRoot
    foreach ($module in @('inventory-service', 'order-service')) {
        $source = Join-Path $root $module
        $destination = Join-Path $workingRoot $module
        New-Item -ItemType Directory -Path $destination | Out-Null
        Copy-Item -LiteralPath (Join-Path $source 'pom.xml') -Destination $destination
        Copy-Item -LiteralPath (Join-Path $source 'src') -Destination $destination -Recurse
    }
    $generatedSource = Join-Path $workingRoot 'order-service/src/test/java/com/example/orders/GeneratedOrderIntegrationTest.java'
    & python (Join-Path $root 'scripts/generate-integration-tests.py') --output $generatedSource
    if ($LASTEXITCODE -ne 0) { throw 'Integration test generation failed.' }
    $mavenArgs = @('-B')
    $repository = Join-Path $root '.tools/repository'
    if (Test-Path $repository) { $mavenArgs += @('-o', "-Dmaven.repo.local=$repository") }
}
$output = Join-Path $workingRoot 'demo-results'
New-Item -ItemType Directory -Force $output | Out-Null
Write-Host "Test logs: $output"
$cases = @(
    @{ Name='01-wrong-total'; File='order-service/src/main/java/com/example/orders/OrderController.java'; Old='reservation.unitPrice().multiply(BigDecimal.valueOf(request.quantity()))'; New='reservation.unitPrice()'; Test='createsAndReadsOrderWithCorrectTotal' },
    @{ Name='02-wrong-route'; File='order-service/src/main/java/com/example/orders/InventoryClient.java'; Old='/api/products/{sku}/reservations'; New='/api/products/{sku}/reservation'; Test='createsAndReadsOrderWithCorrectTotal' },
    @{ Name='03-wrong-payload'; File='order-service/src/main/java/com/example/orders/InventoryClient.java'; Old='Map.of("quantity", quantity)'; New='Map.of("qty", quantity)'; Test='createsAndReadsOrderWithCorrectTotal' },
    @{ Name='04-wrong-error-status'; File='order-service/src/main/java/com/example/orders/InventoryClient.java'; Old='HttpStatus.SERVICE_UNAVAILABLE'; New='HttpStatus.BAD_GATEWAY'; Test='connectionFailureReturns503' },
    @{ Name='05-missing-validation'; File='order-service/src/main/java/com/example/orders/OrderController.java'; Old='@Min(1) int quantity'; New='int quantity'; Test='invalidQuantityNeverCallsInventory' }
)
function Run-Tests([string]$Name, [string]$Selection = '') {
    Write-Host "`n=== $Name ===" -ForegroundColor Cyan
    $arguments = $mavenArgs
    if ($Selection) {
        $arguments += @('-pl','order-service', "-Dtest=$testClass#$Selection")
    } elseif ($Generated) {
        $arguments += @('-pl','order-service', "-Dtest=$testClass")
    }
    $arguments += 'test'
    $ErrorActionPreference = 'Continue'
    try {
        & $maven @arguments *> (Join-Path $output "$Name.log")
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = 'Stop' }
    Get-Content (Join-Path $output "$Name.log") | Select-String 'Tests run:|FAILURE|BUILD SUCCESS|expected:|but was:|AssertionError' | ForEach-Object { Write-Host $_.Line }
    return $code
}
Push-Location $workingRoot
try {
    $baseline = Run-Tests '00-baseline'
    if ($baseline -ne 0) { throw "Baseline failed. See $output/00-baseline.log." }
    if ($Generated) {
        for ($run = 2; $run -le $StabilityRuns; $run++) {
            $name = '00-stability-{0:D2}' -f $run
            if ((Run-Tests $name) -ne 0) { throw "Stability run $run failed. See $output/$name.log." }
        }
    }
    foreach ($case in $cases) {
        $path = Join-Path $workingRoot $case.File
        $original = [System.IO.File]::ReadAllBytes($path)
        $reportPath = Join-Path $workingRoot "order-service/target/surefire-reports/TEST-com.example.orders.$testClass.xml"
        $previousReportTime = (Get-Item -LiteralPath $reportPath).LastWriteTimeUtc
        try {
            $source = [System.IO.File]::ReadAllText($path)
            if (!$source.Contains($case.Old)) { throw "Mutation target missing: $($case.Name)" }
            [System.IO.File]::WriteAllText($path, $source.Replace($case.Old, $case.New))
            Write-Host "FAULT: $($case.Old) -> $($case.New)" -ForegroundColor Yellow
            $result = Run-Tests $case.Name $case.Test
            if ($result -eq 0) { throw "Fault NOT detected: $($case.Name)" }
            if ((Get-Item -LiteralPath $reportPath).LastWriteTimeUtc -le $previousReportTime) {
                throw 'The fault run did not produce a fresh Surefire report.'
            }
            [xml]$report = Get-Content -LiteralPath $reportPath -Raw
            $test = $report.testsuite.testcase
            if (@($test).Count -ne 1 -or $test.name -ne $case.Test -or
                (!$test.failure -and (!$test.error -or $test.error.InnerText -notmatch 'java.lang.AssertionError'))) {
                throw 'Execution failed without the expected test assertion; inspect the log.'
            }
            Copy-Item -LiteralPath $reportPath -Destination (Join-Path $output "TEST-$($case.Name).xml")
            Write-Host 'DETECTED: expected assertion failure.' -ForegroundColor Green
            if ($PauseBetween) { Read-Host 'Press Enter to restore the code and continue' | Out-Null }
        } finally { [System.IO.File]::WriteAllBytes($path, $original) }
    }
    $final = Run-Tests '06-restored'
    if ($final -ne 0) { throw 'Restored suite failed.' }
    Write-Host 'DEMO PASS: baseline green, 5 faults detected, restored suite green.' -ForegroundColor Green
    if ($Generated) { Write-Host "Generated suite passed $StabilityRuns repeated baseline runs and the restored run." }
} finally { Pop-Location }

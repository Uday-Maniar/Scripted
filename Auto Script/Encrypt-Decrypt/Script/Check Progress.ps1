while ($true) {
    $s = Get-Content "$env:TEMP\vault_inplace_status.json" -Raw | ConvertFrom-Json
    "`rState: $($s.State) | Progress: $($s.Percent)% ($($s.Processed)/$($s.Total)) | Updated: $($s.UpdatedAt)   "
    if ($s.State -in @("Completed", "Failed")) {
        Write-Host ""
        if ($s.Error) { Write-Host "Error: $($s.Error)" -ForegroundColor Red }
        break
    }
    Start-Sleep -Seconds 2
}
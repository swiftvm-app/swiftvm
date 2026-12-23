# GitHub's runner runs this before anything of a job, and waits for it to end.
#
# It ends only once SwiftVM has said that the job may run. It must never fail: after a hook that failed, the
# runner still runs the steps of the job that always run. So whatever goes wrong, it goes on waiting.
Write-Host 'SwiftVM checks whether this job may run here.'
while ($true) {
    try {
        $pipe = New-Object System.IO.Pipes.NamedPipeClientStream('.', 'swiftvm-runner', [System.IO.Pipes.PipeDirection]::InOut)
        $pipe.Connect()
        $writer = New-Object System.IO.StreamWriter($pipe)
        $writer.WriteLine($env:GITHUB_RUN_ID)
        $writer.Flush()
        $reader = New-Object System.IO.StreamReader($pipe)
        if ($reader.ReadLine() -eq 'go') { exit 0 }
    } catch {
    }
    Start-Sleep -Seconds 60
}

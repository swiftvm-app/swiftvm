# Holds the job that GitHub's runner is given in a Windows copy, until SwiftVM says that it may run.
#
# It says "ready", waits for the hook in runner-job-started.ps1 to say which run the job belongs to, and
# passes that on. Its input is the answer. Without one it says nothing to the hook, which then waits until
# SwiftVM cuts the power.
$ErrorActionPreference = 'Stop'

$pipe = New-Object System.IO.Pipes.NamedPipeServerStream('swiftvm-runner', [System.IO.Pipes.PipeDirection]::InOut, 1)
[Console]::Out.WriteLine('ready')
$pipe.WaitForConnection()
$reader = New-Object System.IO.StreamReader($pipe)
$run = $reader.ReadLine()
[Console]::Out.WriteLine("run $run")
if ([Console]::In.ReadLine() -eq 'go') {
    $writer = New-Object System.IO.StreamWriter($pipe)
    $writer.WriteLine('go')
    $writer.Flush()
    $pipe.WaitForPipeDrain()
}

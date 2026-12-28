# HEVC

Windows tools for HEVC media processing, queue management, validation and rollback.

[Get-MediaQueue.ps1](workers/queue/Get-MediaQueue.ps1) reads the queue. [Invoke-HEVCCoordinator.ps1](workers/encoding/Invoke-HEVCCoordinator.ps1) coordinates work, and [Test-HEVCEncoding.ps1](workers/encoding/Test-HEVCEncoding.ps1) checks encoded media.

Run `python -m unittest discover -s tests` from the staged directory to check removal decisions without touching live media. Review staging paths and rollback settings before enabling unattended jobs.

The [release](https://github.com/ShahmLabs/HEVC/releases/latest) includes the prebuilt Windows supervisor and checksum manifest. Its source is not included.

## Prepare the workers

Run $runtime = ./workers/Stage.ps1 in PowerShell, then Set-Location $runtime. Use this directory for tests and deployment. The launcher and worker hashes require the original filenames, byte content and sibling layout.

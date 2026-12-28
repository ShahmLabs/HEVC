# HEVC

Windows tools for HEVC media processing, queue management, validation and rollback.

[Get-MediaQueue.ps1](workers/Get-MediaQueue.ps1) reads the queue. [Invoke-HEVCCoordinator.ps1](workers/Invoke-HEVCCoordinator.ps1) coordinates work, and [Test-HEVCEncoding.ps1](workers/Test-HEVCEncoding.ps1) checks encoded media.

Run `python -m unittest discover -s tests` from [workers](workers) to check removal decisions without touching live media. Review staging paths and rollback settings before enabling unattended jobs.

The [release](https://github.com/ShahmLabs/HEVC/releases/latest) includes the prebuilt Windows supervisor and checksum manifest. Its source is not included.

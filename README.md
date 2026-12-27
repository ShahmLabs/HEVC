# HEVC

Windows tools for HEVC media processing, queue management, validation and rollback.

[Get-MediaQueue.ps1](Get-MediaQueue.ps1) reads the queue. [Invoke-HEVCCoordinator.ps1](Invoke-HEVCCoordinator.ps1) coordinates work, and [Test-HEVCEncoding.ps1](Test-HEVCEncoding.ps1) checks encoded media.

Run `python -m unittest test_removals` from this folder to check removal decisions without touching live media. Review staging paths and rollback settings before enabling unattended jobs.

The [release](https://github.com/ShahmLabs/HEVC/releases/latest) includes the prebuilt Windows supervisor and checksum manifest. Its source is not included.

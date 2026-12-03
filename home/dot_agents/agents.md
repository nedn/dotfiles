# Global Agent Guidelines

Common rules shared across coding harnesses on all machines.

## Linux / Headless VM

- **Headless Chrome:** Always pass `--password-store=basic` when running headless Chrome (`google-chrome --headless=new ...`) on Linux / headless VMs. Without it, Chrome stalls before network I/O (likely waiting on an unavailable desktop keyring) and hangs until timeout with a blank page or screenshot.

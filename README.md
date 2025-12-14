# ComfyUI Manifest

A reproducibility toolkit for ComfyUI installations. Snapshot your entire ComfyUI environment and restore it exactly on any machine.

## Features

- **Snapshot your setup** - Capture exact commit hashes of ComfyUI core and all custom nodes
- **Pin Python packages** - Generate a lock file of all installed packages with versions
- **Nightly detection** - Auto-detect nightly vs stable for PyTorch and ONNX Runtime
- **Multiple pinning modes**:
  - Pin to current commits (exact state capture)
  - Pin by date (find commits from a specific point in time)
- **Works with any git source** - GitHub, Codeberg, GitLab, self-hosted, etc.
- **Resilient installation** - Fallback to installed packages if versions unavailable
- **Interactive prompts** - User-friendly setup with sensible defaults

## Prerequisites

- `bash` shell
- `git`
- `curl`
- `jq` (for JSON parsing)
- `uv` or `pip` (Python package manager)

### Install dependencies

**Debian/Ubuntu:**
```bash
sudo apt-get install curl jq
```

**Fedora/CentOS:**
```bash
sudo dnf install curl jq
```

**Install uv (optional but recommended):**
```bash
curl -LsSf https://astral.sh/uv/install.sh | sh
```

## Usage

### 1. Create a Snapshot (manifest.sh)

Run from your ComfyUI parent directory or specify the path when prompted:

```bash
./manifest.sh
```

The script will:
1. Run environment health check (`uv pip check` / `pip check`)
2. Ask for pinning mode (current commits or date-based)
3. Detect or prompt for custom nodes source
4. Generate `output_manifest.txt` with all commit hashes and CUDA configuration
5. Generate `output_packages.txt` with Python package versions
6. Optionally save detected custom nodes to `output_custom-nodes.txt`

**Pinning Options:**
- **Option 1**: Pin to current commits - captures exact state of your installation
- **Option 2**: Auto-detect from local repos - uses newest commit date found
- **Option 3**: Use current date/time
- **Option 4**: Enter custom date/time

### 2. Restore from Snapshot (rebuild.sh)

On a new machine or fresh environment:

```bash
./rebuild.sh [OPTIONS]
```

**Options:**
- `--dry-run` - Show what would be installed without making changes
- `--log [FILE]` - Write log to FILE (default: rebuild.log)
- `--parallel [N]` - Clone custom nodes in parallel with N workers (default: 4)
- `--help` - Show usage information

The script will:
1. Ask for installation location
2. Clone ComfyUI at the specified commit
3. Create a virtual environment (uv or pip, based on manifest or user choice)
4. Install Python packages with resilient error handling:
   - Install PyTorch stack with correct index URL and `--pre` flag for nightly
   - Install git-based packages (one by one with fallback if source unavailable)
   - Install local wheel packages (prompts for alternative URL/path if file missing)
   - Install remaining packages (bulk first, per-package fallback on failure)
5. Clone all custom nodes at their pinned commits
6. Install ONNX Runtime GPU with smart source detection:
   - Nightly: Uses manifest index URL
   - Stable: Uses PyPI
   - Option to enter custom index URL if needed
7. Run post-rebuild verification (`uv pip check`)
8. Cleanup partial installation on failure (optional)

## Output Files

### output_manifest.txt
Human-readable manifest containing:
- Python version
- CUDA version and PyTorch index URL (with nightly detection)
- `PYTORCH_IS_NIGHTLY` flag for nightly builds
- ComfyUI core repo URL and commit hash
- All custom nodes with their repo URLs and commit hashes
- ONNX Runtime GPU version and index URL (nightly index or `pypi`)

### output_packages.txt
A clean pip/uv compatible lock file with:
- All Python packages with exact versions
- Excludes onnxruntime packages (handled separately due to special index requirements)

### rebuild.log
Full log of the rebuild process (created during rebuild).

## Configuration

### GitHub API Token (Optional)

To avoid rate limits when using date-based pinning with many repos, create a GitHub Personal Access Token:

1. Go to https://github.com/settings/tokens/new?scopes=public_repo
2. Create a token with `public_repo` scope
3. Create a `.env` file in the script directory:
   ```
   GITHUB_API_TOKEN=ghp_xxxxxxxxxxxxxxxxxxxx
   ```

### Custom Nodes List

You can pre-define custom nodes in `output_custom-nodes.txt`:
```
https://github.com/user/ComfyUI-CustomNode1.git
https://github.com/user/ComfyUI-CustomNode2.git
https://codeberg.org/user/ComfyUI-CustomNode3.git
```

Or let the script auto-detect from your existing installation.

## Example Workflow

### On your working machine:
```bash
cd /path/to/comfyui-manifest
./manifest.sh
```

### On a new machine:
```bash
./rebuild.sh
```

## Limitations

### Supported Installations
- **uv or pip virtual environments** - The scripts support both `uv` (`.venv`) and standard `pip` (`venv` or `.venv`) environments
- **Linux/macOS** - Bash scripts, not tested on Windows (WSL should work)

### Not Supported
- **Conda environments** - Not compatible with conda/mamba
- **ComfyUI portable/standalone** - Pre-packaged distributions may not work
- **Non-git custom nodes** - Nodes downloaded as ZIP files or via ComfyUI Manager's non-git methods cannot be pinned
- **System-wide Python installations** - Must use a virtual environment

### What's NOT Backed Up
- **Models** - Checkpoints, LoRAs, VAEs, etc. (too large, manage separately)
- **Workflows** - Your `.json` workflow files
- **Outputs** - Generated images
- **ComfyUI settings** - User preferences and configurations
- **Input files** - Images, masks, and other inputs

### Known Issues
- Date-based pinning for non-GitHub repos requires the node to be installed locally
- Some packages with complex build requirements may fail to reinstall on different systems
- Custom nodes with their own `requirements.txt` are not automatically installed - you may need to run `pip install -r requirements.txt` in each node's folder manually

## Notes

- **Nightly detection**: Both PyTorch and ONNX Runtime automatically detect nightly (`.dev`) vs stable versions and store the correct index URL
- **Resilient installation**: If a package version is unavailable, the script checks if it's already installed and continues with a warning
- When using `uv`, the rebuild script uses `--index-strategy unsafe-best-match` to handle mixed package indexes (PyPI + PyTorch CUDA)
- ONNX Runtime GPU offers custom URL option if the manifest URL becomes invalid
- Date-based pinning uses local git history first, falls back to GitHub API for non-installed nodes
- The virtual environment type (uv/pip) is recorded in the manifest and used during rebuild

## Version
1.0.0 - Initial release

1.1.0 - This version (is not backward compatible with 1.0.0)

## License

MIT License - see [LICENSE](LICENSE) file.

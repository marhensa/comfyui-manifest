#!/bin/bash

# ==============================================================================
# CONFIGURATION SECTION: Paths and Files
# ==============================================================================

# NOTE: This script assumes you are running it in the directory where your
# MANIFEST and LOCK files are located, and where you want the new "ComfyUI"
# folder to be created.

MANIFEST_FILE="output_manifest.txt"
LOCK_FILE="output_packages.txt"
COMFYUI_FOLDER_NAME="ComfyUI" # The name of the ComfyUI folder to create

# Store the original directory where manifest files are located
SCRIPT_DIR="$(pwd)"

# Virtual environment type (will be read from manifest or prompted)
VENV_TYPE=""

# ==============================================================================
# FUNCTIONS
# ==============================================================================

# Prompt user for installation location
prompt_install_location() {
    echo ""
    echo "Where would you like to rebuild ComfyUI?"
    echo "  1) Here (current directory: $(pwd))"
    echo "  2) Enter a custom path"
    echo ""
    read -p "Choose [1/2]: " choice
    
    case "$choice" in
        1)
            COMFYUI_DIR="./$COMFYUI_FOLDER_NAME"
            ;;
        2)
            read -p "Enter the parent directory path (ComfyUI folder will be created inside): " custom_path
            # Remove trailing slash if present
            custom_path="${custom_path%/}"
            # Expand ~ to home directory
            custom_path="${custom_path/#\~/$HOME}"
            if [ ! -d "$custom_path" ]; then
                echo "ERROR: Directory does not exist: $custom_path"
                exit 1
            fi
            COMFYUI_DIR="$custom_path/$COMFYUI_FOLDER_NAME"
            ;;
        *)
            echo "Invalid choice. Using current directory."
            COMFYUI_DIR="./$COMFYUI_FOLDER_NAME"
            ;;
    esac
    
    echo "ComfyUI will be created at: $COMFYUI_DIR"
}

# Prompt user for venv type if not in manifest
prompt_venv_type() {
    echo ""
    echo "Which virtual environment manager would you like to use?"
    echo "  1) uv (recommended - faster installation)"
    echo "  2) pip (standard Python venv)"
    echo ""
    read -p "Choose [1/2]: " choice
    
    case "$choice" in
        1)
            VENV_TYPE="uv"
            ;;
        2)
            VENV_TYPE="pip"
            ;;
        *)
            echo "Invalid choice. Using uv."
            VENV_TYPE="uv"
            ;;
    esac
}

# Function to extract a value from the manifest file
get_manifest_value() {
    local key="$1"
    # FIX: Use -f2- to ensure the full URL (Field 2 and all subsequent fields) is captured.
    grep "^$key:" "$SCRIPT_DIR/$MANIFEST_FILE" | cut -d':' -f2- | xargs
}

# Helper function to run pip install with correct tool
pip_install() {
    if [ "$VENV_TYPE" = "uv" ]; then
        uv pip install "$@"
    else
        pip install "$@"
    fi
}

# Function to execute git clone and checkout
git_clone_and_checkout() {
    local repo_url="$1"
    local commit_hash="$2"
    local node_name="$3"
    local clone_path="$4"
    local subshell_succeeded=0 # Status flag for the subshell

    echo "   Cloning $node_name..."
    git clone --quiet "$repo_url" "$clone_path" 2>/dev/null

    if [ $? -ne 0 ]; then
        echo "   -> WARNING: Failed to clone $node_name from $repo_url. Skipping checkout."
        return 1
    fi

    echo "   Checking out commit $commit_hash..."
    ( # START Subshell: all Git operations happen here
        cd "$clone_path" || exit 1

        # 1. Pin to the specific commit hash (detached HEAD)
        git checkout --quiet "$commit_hash" 2>/dev/null

        if [ $? -ne 0 ]; then
            exit 1 # Failed to checkout commit
        fi

        # 2. Determine the default branch (e.g., 'main' or 'master')
        # Uses 'origin/HEAD' to find the remote's default branch name
        local default_branch=$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null | sed 's/origin\///')

        if [ -z "$default_branch" ]; then
            default_branch="master" # Fallback if remote HEAD info is unavailable
        fi

        # 3. Create/Move the local default branch to the pinned commit
        # The '-B' flag ensures the branch is created if it doesn't exist or reset if it does.
        git branch -f "$default_branch" "$commit_hash" 2>/dev/null

        # 4. Attach HEAD to the local default branch.
        git checkout --quiet "$default_branch" 2>/dev/null

    ) # END Subshell

    subshell_exit_code=$?

    if [ $subshell_exit_code -ne 0 ]; then
        echo "   -> ERROR: Failed to pin and attach branch pointer for $node_name. Update may be messy."
        return 1
    else
        # FIX: Get the final, active branch name after the subshell succeeded
        local final_branch=$( ( cd "$clone_path" && git rev-parse --abbrev-ref HEAD ) 2>/dev/null | xargs )

        # If HEAD is still detached (some rare repos), use the commit hash instead of the branch name
        if [[ "$final_branch" == "HEAD" || -z "$final_branch" ]]; then
            final_branch="detached-commit ($commit_hash)"
        fi

        echo "   -> SUCCESS: $node_name pinned to $commit_hash and set on branch '$final_branch' for future updates."
        return 0
    fi
}

# ==============================================================================
# MAIN REBUILD PROCESS
# ==============================================================================

echo "--- ComfyUI Environment Rebuild Script ---"

# --- 0. Validation ---
if ! command -v git &> /dev/null; then
    echo "ERROR: 'git' is required but not installed. Please install git and try again."
    exit 1
fi

if [ ! -f "$MANIFEST_FILE" ] || [ ! -f "$LOCK_FILE" ]; then
    echo "ERROR: Required files ($MANIFEST_FILE and $LOCK_FILE) not found in current directory."
    exit 1
fi
echo "Manifest and lock files found. Starting rebuild..."

# Prompt user for installation location
prompt_install_location

# Dynamic loading of PYTHON_VERSION from the manifest
PYTHON_VERSION=$(get_manifest_value "PYTHON_VERSION")
if [ -z "$PYTHON_VERSION" ]; then
    echo "FATAL: Could not read PYTHON_VERSION from $MANIFEST_FILE. Aborting."
    exit 1
fi
echo "Target Python Version found: $PYTHON_VERSION"

# --- 1. Clone ComfyUI Core and Pin Commit ---
echo ""
echo "--- 1. Cloning ComfyUI Core ---"
CORE_REPO=$(get_manifest_value "COMFYUI_CORE_REPO")
CORE_COMMIT=$(get_manifest_value "COMFYUI_CORE_COMMIT")

if [ -d "$COMFYUI_DIR" ]; then
    echo ""
    echo "============================================="
    echo "WARNING: $COMFYUI_DIR already exists!"
    echo "============================================="
    echo ""
    echo "Options:"
    echo "  1) Remove the existing folder and continue"
    echo "  2) Choose a different location"
    echo "  3) Abort"
    echo ""
    read -p "Choose [1/2/3]: " exist_choice
    
    case "$exist_choice" in
        1)
            echo "Removing $COMFYUI_DIR..."
            # Make all files writable first (git can create read-only files)
            chmod -R u+w "$COMFYUI_DIR" 2>/dev/null
            rm -rf "$COMFYUI_DIR"
            if [ -d "$COMFYUI_DIR" ]; then
                echo "ERROR: Failed to remove $COMFYUI_DIR."
                echo "Try running: sudo rm -rf $COMFYUI_DIR"
                exit 1
            fi
            echo "Removed successfully."
            ;;
        2)
            prompt_install_location
            # Re-check if new location exists
            if [ -d "$COMFYUI_DIR" ]; then
                echo "ERROR: $COMFYUI_DIR also exists. Please choose an empty location."
                exit 1
            fi
            ;;
        *)
            echo "Aborting."
            exit 1
            ;;
    esac
fi

git_clone_and_checkout "$CORE_REPO" "$CORE_COMMIT" "ComfyUI Core" "$COMFYUI_DIR"

if [ $? -ne 0 ]; then
    echo "FATAL: Failed to clone and pin ComfyUI Core. Aborting."
    exit 1
fi

# --- 2. Determine Virtual Environment Type ---
MANIFEST_VENV_TYPE=$(get_manifest_value "VENV_TYPE")
if [ -n "$MANIFEST_VENV_TYPE" ]; then
    VENV_TYPE="$MANIFEST_VENV_TYPE"
    echo ""
    echo "Using virtual environment type from manifest: $VENV_TYPE"
else
    prompt_venv_type
fi

# --- 2. Create Virtual Environment and Activate ---
echo ""
echo "--- 2. Setting up Virtual Environment (Python $PYTHON_VERSION) ---"
cd "$COMFYUI_DIR" || exit 1
VENV_PATH="./.venv"

if [ "$VENV_TYPE" = "uv" ]; then
    # Check if uv is installed
    if ! command -v uv &> /dev/null; then
        echo "ERROR: 'uv' is not installed. Please install it first:"
        echo "  curl -LsSf https://astral.sh/uv/install.sh | sh"
        echo ""
        echo "Or choose pip instead by editing the manifest (VENV_TYPE: pip)"
        exit 1
    fi
    
    # Create VENV using uv with the recorded Python version and the essential --seed flag
    uv venv "$VENV_PATH" --python "$PYTHON_VERSION" --seed
    if [ $? -ne 0 ]; then
        echo "FATAL: Failed to create uv venv with Python $PYTHON_VERSION. Please ensure this version is available on your system."
        exit 1
    fi
    echo "uv virtual environment created with --seed."
else
    # Create VENV using standard python venv
    python$PYTHON_VERSION -m venv "$VENV_PATH" 2>/dev/null || python3 -m venv "$VENV_PATH"
    if [ $? -ne 0 ]; then
        echo "FATAL: Failed to create venv with Python $PYTHON_VERSION. Please ensure this version is available on your system."
        exit 1
    fi
    echo "Python virtual environment created."
fi

source "$VENV_PATH/bin/activate"
echo "Virtual environment activated: $VENV_PATH"

# Upgrade pip for standard venv
if [ "$VENV_TYPE" = "pip" ]; then
    pip install --upgrade pip
fi

# --- 3. Install All Python Dependencies from Lock File ---
echo ""
echo "--- 3. Installing All Python Dependencies from Lock File ---"
echo "The lock file contains --extra-index-url for PyTorch/CUDA packages."

if [ "$VENV_TYPE" = "uv" ]; then
    uv pip install -r "$SCRIPT_DIR/$LOCK_FILE" --index-strategy unsafe-best-match
else
    pip install -r "$SCRIPT_DIR/$LOCK_FILE"
fi

if [ $? -ne 0 ]; then
    echo "ERROR: Failed to install dependencies from lock file."
    exit 1
fi
echo "Main Python dependencies installed."

# --- 4. Install ONNX Runtime GPU ---
# Remove onnxruntime (CPU) if it was installed - conflicts with onnxruntime-gpu
if [ "$VENV_TYPE" = "uv" ]; then
    if uv pip show onnxruntime &>/dev/null; then
        echo "Removing onnxruntime (CPU) to avoid conflicts with onnxruntime-gpu..."
        uv pip uninstall onnxruntime -y &>/dev/null
    fi
else
    if pip show onnxruntime &>/dev/null; then
        echo "Removing onnxruntime (CPU) to avoid conflicts with onnxruntime-gpu..."
        pip uninstall onnxruntime -y &>/dev/null
    fi
fi

ONNXRUNTIME_GPU_VERSION=$(get_manifest_value "ONNXRUNTIME_GPU")
ONNXRUNTIME_GPU_INDEX_URL=$(get_manifest_value "ONNXRUNTIME_GPU_INDEX_URL")

if [ -n "$ONNXRUNTIME_GPU_VERSION" ]; then
    echo ""
    echo "--- 4. Installing ONNX Runtime GPU ---"
    
    # Detect CUDA version from installed torch
    TORCH_CUDA_VERSION=$(python -c "import torch; print(torch.version.cuda)" 2>/dev/null || echo "unknown")
    echo ""
    echo "Detected PyTorch CUDA version: $TORCH_CUDA_VERSION"
    echo ""
    echo "ONNX Runtime GPU installation options:"
    echo "  1) Nightly build (latest features, may support newer CUDA)"
    echo "  2) Stable from PyPI (recommended for compatibility)"
    echo "  3) Skip installation"
    echo ""
    read -p "Choose [1/2/3]: " onnx_choice
    
    case "$onnx_choice" in
        1)
            echo ""
            echo "Nightly build selected."
            
            # Get CUDA major version (e.g., "13" from "13.0")
            CUDA_MAJOR=$(echo "$TORCH_CUDA_VERSION" | cut -d'.' -f1)
            
            # Auto-select URL based on CUDA version
            case "$CUDA_MAJOR" in
                11)
                    echo ""
                    echo "Note: CUDA 11 does not have a nightly build."
                    echo "However, there is a stable build available from a special index (not PyPI)."
                    echo ""
                    read -p "Install CUDA 11 stable from special index instead? [y/N]: " cuda11_choice
                    if [[ "$cuda11_choice" =~ ^[Yy]$ ]]; then
                        NIGHTLY_URL="https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/onnxruntime-cuda-11/pypi/simple/"
                        USE_PRE_FLAG=""
                        echo "Using CUDA 11 stable index."
                    else
                        echo "Skipping ONNX Runtime GPU installation."
                        NIGHTLY_URL=""
                    fi
                    ;;
                12)
                    NIGHTLY_URL="https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ORT-Nightly/pypi/simple/"
                    USE_PRE_FLAG="--pre"
                    echo "Detected CUDA $CUDA_MAJOR - using ONNX Runtime CUDA 12 nightly index."
                    ;;
                13)
                    NIGHTLY_URL="https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ort-cuda-13-nightly/pypi/simple/"
                    USE_PRE_FLAG="--pre"
                    echo "Detected CUDA $CUDA_MAJOR - using ONNX Runtime CUDA 13 nightly index."
                    ;;
                *)
                    echo ""
                    echo "Unknown CUDA version: $TORCH_CUDA_VERSION"
                    echo "Please check https://onnxruntime.ai/docs/install/ for the correct index URL."
                    echo ""
                    echo "Known URLs for reference:"
                    echo "  - CUDA 11 (stable): https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/onnxruntime-cuda-11/pypi/simple/"
                    echo "  - CUDA 12 (nightly): https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ORT-Nightly/pypi/simple/"
                    echo "  - CUDA 13 (nightly): https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ort-cuda-13-nightly/pypi/simple/"
                    echo ""
                    read -p "Enter the index URL for CUDA $TORCH_CUDA_VERSION (or press Enter to skip): " NIGHTLY_URL
                    
                    if [ -n "$NIGHTLY_URL" ]; then
                        read -p "Is this a nightly/pre-release build? [y/N]: " is_prerelease
                        if [[ "$is_prerelease" =~ ^[Yy]$ ]]; then
                            USE_PRE_FLAG="--pre"
                        else
                            USE_PRE_FLAG=""
                        fi
                    fi
                    ;;
            esac
            
            # Skip if no URL was set (user chose to skip)
            if [ -z "$NIGHTLY_URL" ]; then
                echo "Skipping ONNX Runtime GPU installation."
            else
            
            echo ""
            echo "Using index URL: $NIGHTLY_URL"
            echo "Attempting pinned version: $ONNXRUNTIME_GPU_VERSION"
            
            # Try installing the pinned version first
            pip_install "$ONNXRUNTIME_GPU_VERSION" $USE_PRE_FLAG --index-url "$NIGHTLY_URL" 2>/dev/null
            if [ $? -ne 0 ]; then
                echo "Pinned version not found (nightly builds are ephemeral)."
                echo "Attempting to install latest onnxruntime-gpu..."
                
                pip_install onnxruntime-gpu $USE_PRE_FLAG --index-url "$NIGHTLY_URL"
                if [ $? -ne 0 ]; then
                    echo ""
                    echo "============================================="
                    echo "WARNING: Failed to install onnxruntime-gpu!"
                    echo "============================================="
                    echo ""
                    read -p "Continue anyway? [y/N]: " continue_choice
                    if [[ ! "$continue_choice" =~ ^[Yy]$ ]]; then
                        echo "Aborting."
                        deactivate
                        exit 1
                    fi
                else
                    echo "ONNX Runtime GPU installed successfully."
                fi
            else
                echo "ONNX Runtime GPU installed successfully."
            fi
            
            fi  # End of NIGHTLY_URL check
            ;;
        2)
            echo ""
            echo "Installing stable onnxruntime-gpu from PyPI..."
            pip_install onnxruntime-gpu
            if [ $? -ne 0 ]; then
                echo "WARNING: Failed to install onnxruntime-gpu from PyPI."
                read -p "Continue anyway? [y/N]: " continue_choice
                if [[ ! "$continue_choice" =~ ^[Yy]$ ]]; then
                    echo "Aborting."
                    deactivate
                    exit 1
                fi
            else
                echo "ONNX Runtime GPU (stable) installed successfully."
            fi
            ;;
        3)
            echo "Skipping ONNX Runtime GPU installation."
            ;;
        *)
            echo "Invalid choice. Skipping ONNX Runtime GPU installation."
            ;;
    esac
else
    echo "Note: No ONNX Runtime GPU version specified in manifest. Skipping."
fi

echo "All Python dependencies installed."

# --- 5. Clone and Pin Custom Nodes ---
echo ""
echo "--- 5. Cloning and Pinning Custom Nodes ---"
CUSTOM_NODES_DIR="./custom_nodes"
mkdir -p "$CUSTOM_NODES_DIR"

# Filter the manifest to get only custom node lines
# FIX: Use grep -E '^[^-#]' to skip lines starting with # (comments) and - (separator lines)
grep '|' "$SCRIPT_DIR/$MANIFEST_FILE" | grep -E '^[^-#]' | while read LINE; do
    # Extract URL and COMMIT hash from the manifest line
    REPO_URL=$(echo "$LINE" | awk -F '|' '{print $2}' | xargs)
    COMMIT_HASH=$(echo "$LINE" | awk -F '|' '{print $3}' | xargs)
    NODE_NAME=$(echo "$LINE" | awk -F '|' '{print $1}' | xargs)

    # Check for sentinel values
    if [[ "$COMMIT_HASH" == "CLONE_FAILED" || "$COMMIT_HASH" == "NO_COMMIT_FOUND_BEFORE_DATE" || "$COMMIT_HASH" == "NOT_INSTALLED_LOCALLY" ]]; then
        echo "   -> SKIPPED $NODE_NAME: Manifest reports $COMMIT_HASH. Manual installation required."
        continue
    fi

    NODE_CLONE_PATH="$CUSTOM_NODES_DIR/$NODE_NAME"

    # Execute clone and checkout
    git_clone_and_checkout "$REPO_URL" "$COMMIT_HASH" "$NODE_NAME" "$NODE_CLONE_PATH"
done

# --- 6. Final Steps ---
echo ""
echo "--- REBUILD COMPLETE ---"
echo "Your ComfyUI environment is rebuilt in the $COMFYUI_DIR directory."
echo "You can now run: source .venv/bin/activate && python main.py"
deactivate

# END

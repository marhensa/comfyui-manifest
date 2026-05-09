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

# Command line flags
DRY_RUN=false
LOG_FILE="$SCRIPT_DIR/rebuild.log"
PARALLEL_CLONES=0  # 0 means sequential (default), >0 means parallel with N workers

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --log)
            shift
            if [[ -n "$1" && ! "$1" =~ ^-- ]]; then
                LOG_FILE="$1"
                shift
            fi
            ;;
        --parallel)
            shift
            if [[ -n "$1" && "$1" =~ ^[0-9]+$ ]]; then
                PARALLEL_CLONES="$1"
                shift
            else
                PARALLEL_CLONES=4  # Default to 4 workers if no number specified
            fi
            ;;
        --help|-h)
            echo "Usage: ./rebuild.sh [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --dry-run       Show what would be done without making changes"
            echo "  --log [FILE]    Write log to FILE (default: rebuild.log)"
            echo "  --parallel [N]  Clone custom nodes in parallel with N workers (default: 4)"
            echo "                  WARNING: May hit GitHub rate limits with many nodes"
            echo "  --help          Show this help message"
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            echo "Use --help for usage information."
            exit 1
            ;;
    esac
done

# Setup logging (tee to both console and log file)
if [ "$DRY_RUN" = false ]; then
    # Start logging
    exec > >(tee -a "$LOG_FILE") 2>&1
    echo ""
    echo "Logging to: $LOG_FILE"
    echo "==============================================="
    echo "Rebuild started at: $(date)"
    echo "==============================================="
fi

# Cleanup function for failed builds
cleanup_on_failure() {
    local exit_code=$?
    if [ $exit_code -ne 0 ] && [ -n "$COMFYUI_DIR" ] && [ -d "$COMFYUI_DIR" ]; then
        echo ""
        echo "============================================="
        echo "BUILD FAILED - Cleanup Option"
        echo "============================================="
        echo ""
        echo "The rebuild failed. A partial installation exists at: $COMFYUI_DIR"
        echo ""
        read -p "Remove the partial installation? [y/N]: " cleanup_choice
        if [[ "$cleanup_choice" =~ ^[Yy]$ ]]; then
            echo "Removing $COMFYUI_DIR..."
            chmod -R u+w "$COMFYUI_DIR" 2>/dev/null
            rm -rf "$COMFYUI_DIR"
            echo "Cleaned up."
        else
            echo "Partial installation left at: $COMFYUI_DIR"
        fi
    fi
    exit $exit_code
}

# Set trap for cleanup on failure (only if not dry-run)
if [ "$DRY_RUN" = false ]; then
    trap cleanup_on_failure EXIT
fi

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

# Dry-run mode: display what would be done and exit
if [ "$DRY_RUN" = true ]; then
    echo ""
    echo "============================================="
    echo "DRY-RUN MODE - No changes will be made"
    echo "============================================="
    echo ""
    echo "Would install to: $COMFYUI_DIR"
    echo "Python version: $PYTHON_VERSION"
    echo ""
    
    CORE_REPO=$(get_manifest_value "COMFYUI_CORE_REPO")
    CORE_COMMIT=$(get_manifest_value "COMFYUI_CORE_COMMIT")
    CUDA_VERSION=$(get_manifest_value "CUDA_VERSION")
    PYTORCH_INDEX_URL=$(get_manifest_value "PYTORCH_INDEX_URL")
    ONNX_VERSION=$(get_manifest_value "ONNXRUNTIME_GPU")
    ONNX_INDEX=$(get_manifest_value "ONNXRUNTIME_GPU_INDEX_URL")
    
    echo "ComfyUI Core:"
    echo "  Repo: $CORE_REPO"
    echo "  Commit: $CORE_COMMIT"
    echo ""
    echo "CUDA Configuration:"
    echo "  Version: $CUDA_VERSION"
    echo "  PyTorch Index: $PYTORCH_INDEX_URL"
    if [ -n "$ONNX_VERSION" ]; then
        echo "  ONNX Runtime: $ONNX_VERSION"
        echo "  ONNX Index: $ONNX_INDEX"
    fi
    echo ""
    
    # Count packages
    LOCK_FILE_PATH="$SCRIPT_DIR/$LOCK_FILE"
    TOTAL_PKGS=$(wc -l < "$LOCK_FILE_PATH" | xargs)
    GIT_PKGS_COUNT=$(grep -c ' @ git+' "$LOCK_FILE_PATH" 2>/dev/null || echo "0")
    LOCAL_PKGS_COUNT=$(grep -c ' @ file://' "$LOCK_FILE_PATH" 2>/dev/null || echo "0")
    
    echo "Python Packages:"
    echo "  Total packages: $TOTAL_PKGS"
    echo "  Git-based packages: $GIT_PKGS_COUNT"
    echo "  Local wheel packages: $LOCAL_PKGS_COUNT"
    echo ""
    
    # Count custom nodes
    NODES_COUNT=$(grep -c '|' "$SCRIPT_DIR/$MANIFEST_FILE" 2>/dev/null || echo "0")
    echo "Custom Nodes: $NODES_COUNT"
    if [ "$PARALLEL_CLONES" -gt 0 ]; then
        echo "  Cloning mode: Parallel ($PARALLEL_CLONES workers)"
    else
        echo "  Cloning mode: Sequential"
    fi
    echo ""
    echo "============================================="
    echo "Use ./rebuild.sh without --dry-run to execute"
    echo "============================================="
    exit 0
fi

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


# --- 3. Multi-step Python Dependency Installation ---
echo ""
echo "--- 3. Multi-step Python Dependency Installation ---"

# Read and parse the lock file
LOCK_FILE_PATH="$SCRIPT_DIR/$LOCK_FILE"
if [ ! -f "$LOCK_FILE_PATH" ]; then
    echo "ERROR: Lock file not found: $LOCK_FILE_PATH"
    exit 1
fi

# Remove any --extra-index-url lines (should not be present, but just in case)
LOCK_CONTENTS=$(grep -v '^--extra-index-url' "$LOCK_FILE_PATH")

# Helper: extract version for a package from lock file
get_pkg_version() {
    local pkg="$1"
    echo "$LOCK_CONTENTS" | grep -E "^$pkg==" | head -n1 | cut -d'=' -f3
}

# Helper: extract full spec for a package from lock file
get_pkg_spec() {
    local pkg="$1"
    echo "$LOCK_CONTENTS" | grep -E "^$pkg==|^$pkg==|^$pkg==|^$pkg==" | head -n1
}

# 1. Install CUDA packages first (torch, torchvision, torchaudio, xformers)
# Read PYTORCH_INDEX_URL and IS_NIGHTLY from manifest (single source of truth)
CUDA_INDEX_URL=$(get_manifest_value "PYTORCH_INDEX_URL")
PYTORCH_IS_NIGHTLY=$(get_manifest_value "PYTORCH_IS_NIGHTLY")

CUDA_PKGS=(torch torchvision torchaudio xformers)
CUDA_INSTALL_LIST=()
for pkg in "${CUDA_PKGS[@]}"; do
    spec=$(echo "$LOCK_CONTENTS" | grep -E "^$pkg==")
    if [ -n "$spec" ]; then
        CUDA_INSTALL_LIST+=("$spec")
    fi
done

# Determine if we need --pre flag for nightly builds
PRE_FLAG=""
if [ "$PYTORCH_IS_NIGHTLY" = "true" ]; then
    PRE_FLAG="--pre"
    echo "Detected nightly PyTorch - using --pre flag"
fi

if [ -n "$CUDA_INDEX_URL" ] && [ "$CUDA_INDEX_URL" != "none" ]; then
    echo "Installing CUDA packages with index: $CUDA_INDEX_URL"
    echo "Installing torch, torchvision, torchaudio, and xformers from that index."
    if [ "${#CUDA_INSTALL_LIST[@]}" -gt 0 ]; then
        if [ "$VENV_TYPE" = "uv" ]; then
            uv pip install $PRE_FLAG --extra-index-url "$CUDA_INDEX_URL" "${CUDA_INSTALL_LIST[@]}"
        else
            pip install $PRE_FLAG --extra-index-url "$CUDA_INDEX_URL" "${CUDA_INSTALL_LIST[@]}"
        fi
        if [ $? -ne 0 ]; then
            echo "ERROR: Failed to install CUDA packages."
            exit 1
        fi
    fi
else
    echo "No CUDA index URL found in manifest. Installing torch packages from PyPI."
    if [ "${#CUDA_INSTALL_LIST[@]}" -gt 0 ]; then
        if [ "$VENV_TYPE" = "uv" ]; then
            uv pip install "${CUDA_INSTALL_LIST[@]}"
        else
            pip install "${CUDA_INSTALL_LIST[@]}"
        fi
        if [ $? -ne 0 ]; then
            echo "ERROR: Failed to install CUDA packages."
            exit 1
        fi
    fi
fi


# 1.5. Install build dependencies needed for git packages
# BUILD_DEPS=("packaging" "setuptools" "wheel")
BUILD_DEPS=("packaging")
echo "Installing build dependencies for git packages..."
for dep in "${BUILD_DEPS[@]}"; do
    spec=$(echo "$LOCK_CONTENTS" | grep -E "^$dep==" | head -n1)
    if [ -n "$spec" ]; then
        echo "  Installing $dep..."
        if [ "$VENV_TYPE" = "uv" ]; then
            uv pip install "$spec"
        else
            pip install "$spec"
        fi
        if [ $? -ne 0 ]; then
            echo "WARNING: Failed to install build dependency $dep."
        fi
    fi
done

# 2. Install git+ packages (one by one for resilient error handling)
mapfile -t GIT_PKGS < <(echo "$LOCK_CONTENTS" | grep -E ' @ git\+' || true)
FAILED_GIT_PKGS=()
# Packages that require --no-build-isolation for installation
# NEED_NO_BUILD_ISOLATION=("sageattention", "ffmpy", "sam-2", "cstr")
NEED_NO_BUILD_ISOLATION=("sageattention")
if [ "${#GIT_PKGS[@]}" -gt 0 ]; then
    echo "Installing git+ packages (${#GIT_PKGS[@]} packages)..."
    for pkg_spec in "${GIT_PKGS[@]}"; do
        # Extract package name from spec (e.g., "cstr @ git+https://..." -> "cstr")
        pkg_name=$(echo "$pkg_spec" | awk '{print $1}')
        echo "  Installing $pkg_name..."
        
        # Check if this package needs --no-build-isolation
        use_no_build_isolation=false
        for need_pkg in "${NEED_NO_BUILD_ISOLATION[@]}"; do
            if [ "$pkg_name" = "$need_pkg" ]; then
                use_no_build_isolation=true
                break
            fi
        done
        
        # Build the install command
        if [ "$use_no_build_isolation" = true ]; then
            echo "    Using --no-build-isolation for $pkg_name"
            if [ "$VENV_TYPE" = "uv" ]; then
                install_cmd="uv pip install --no-build-isolation \"$pkg_spec\""
            else
                install_cmd="pip install --no-build-isolation \"$pkg_spec\""
            fi
        else
            if [ "$VENV_TYPE" = "uv" ]; then
                install_cmd="uv pip install \"$pkg_spec\""
            else
                install_cmd="pip install \"$pkg_spec\""
            fi
        fi
        
        # Execute the install command (show errors for debugging)
        eval "$install_cmd"
        
        if [ $? -ne 0 ]; then
            # Check if package is already installed
            if [ "$VENV_TYPE" = "uv" ]; then
                installed_version=$(uv pip show "$pkg_name" 2>/dev/null | grep -i "^version:" | cut -d':' -f2 | xargs)
            else
                installed_version=$(pip show "$pkg_name" 2>/dev/null | grep -i "^version:" | cut -d':' -f2 | xargs)
            fi
            
            if [ -n "$installed_version" ]; then
                echo "    WARNING: Failed to install from git, but $pkg_name==$installed_version is already installed."
                FAILED_GIT_PKGS+=("$pkg_name (using installed $installed_version)")
            else
                echo ""
                echo "    ERROR: Failed to install $pkg_name and it's not installed."
                echo "    Install command was: $install_cmd"
                read -p "    Continue anyway? [y/N]: " continue_choice
                if [[ ! "$continue_choice" =~ ^[Yy]$ ]]; then
                    echo "Aborting."
                    deactivate
                    exit 1
                fi
                FAILED_GIT_PKGS+=("$pkg_name (MISSING)")
            fi
        fi
    done
fi

# 3. Install file:// (local wheel) packages - with resilient error handling
mapfile -t LOCAL_PKGS < <(echo "$LOCK_CONTENTS" | grep -E ' @ file://' || true)
FAILED_LOCAL_PKGS=()
if [ "${#LOCAL_PKGS[@]}" -gt 0 ]; then
    echo "Installing local wheel packages (${#LOCAL_PKGS[@]} packages)..."
    for pkg_spec in "${LOCAL_PKGS[@]}"; do
        # Extract package name and file path
        pkg_name=$(echo "$pkg_spec" | awk '{print $1}')
        file_path=$(echo "$pkg_spec" | sed 's/.* @ file:\/\///')
        
        echo "  Installing $pkg_name from local file..."
        
        # Check if file exists
        if [ ! -f "$file_path" ]; then
            echo ""
            echo "    WARNING: Wheel file not found: $file_path"
            echo ""
            echo "    You can provide a URL or local path to the wheel file."
            echo "    Examples:"
            echo "      URL:   https://github.com/user/repo/releases/download/v1.0/package.whl"
            echo "      Local: /home/user/wheels/package.whl"
            echo ""
            echo "    Options:"
            echo "      1) Enter alternative path/URL to wheel"
            echo "      2) Skip this package"
            echo ""
            read -p "    Choose [1/2]: " wheel_choice
            
            case "$wheel_choice" in
                1)
                    read -p "    Enter wheel path or URL: " alt_path
                    if [ -n "$alt_path" ]; then
                        echo "    Installing from: $alt_path"
                        
                        # Detect if it's a URL or local path
                        if [[ "$alt_path" =~ ^https?:// ]]; then
                            # It's a URL - pip/uv handle URL-encoded chars like %2B automatically
                            if [ "$VENV_TYPE" = "uv" ]; then
                                uv pip install "$alt_path"
                            else
                                pip install "$alt_path"
                            fi
                        else
                            # It's a local path - check if it exists
                            if [ -f "$alt_path" ]; then
                                if [ "$VENV_TYPE" = "uv" ]; then
                                    uv pip install "$alt_path"
                                else
                                    pip install "$alt_path"
                                fi
                            else
                                echo "    ERROR: File not found: $alt_path"
                                FAILED_LOCAL_PKGS+=("$pkg_name (file not found: $alt_path)")
                                continue
                            fi
                        fi
                        
                        if [ $? -ne 0 ]; then
                            echo "    WARNING: Failed to install from alternative source."
                            FAILED_LOCAL_PKGS+=("$pkg_name (install failed from: $alt_path)")
                        else
                            echo "    Installed successfully."
                        fi
                    else
                        FAILED_LOCAL_PKGS+=("$pkg_name (skipped - no path provided)")
                    fi
                    ;;
                *)
                    FAILED_LOCAL_PKGS+=("$pkg_name (skipped - file not found)")
                    echo "    Skipping $pkg_name."
                    ;;
            esac
        else
            # File exists, install normally
            if [ "$VENV_TYPE" = "uv" ]; then
                uv pip install "$pkg_spec"
            else
                pip install "$pkg_spec"
            fi
            if [ $? -ne 0 ]; then
                echo "    WARNING: Failed to install $pkg_name."
                FAILED_LOCAL_PKGS+=("$pkg_name (install failed)")
            fi
        fi
    done
fi

# 4. Install the rest (excluding above) - with resilient error handling
# First, filter and get individual package specs
mapfile -t REST_PKGS < <(echo "$LOCK_CONTENTS" | grep -v -E ' @ git\+| @ file://|^torch==|^torchvision==|^torchaudio==|^xformers==|^#|^$' || true)
FAILED_PYPI_PKGS=()

if [ "${#REST_PKGS[@]}" -gt 0 ]; then
    echo "Installing remaining PyPI packages (${#REST_PKGS[@]} packages)..."
    
    # Try bulk install first for speed
    if [ "$VENV_TYPE" = "uv" ]; then
        uv pip install "${REST_PKGS[@]}" 2>/dev/null
    else
        pip install "${REST_PKGS[@]}" 2>/dev/null
    fi
    
    if [ $? -ne 0 ]; then
        echo ""
        echo "Bulk install failed. Falling back to per-package installation..."
        echo ""
        
        for pkg_spec in "${REST_PKGS[@]}"; do
            # Skip empty lines and comments
            [[ -z "$pkg_spec" || "$pkg_spec" =~ ^# ]] && continue
            
            # Extract package name (handle both "pkg==version" and "pkg @ ...")
            pkg_name=$(echo "$pkg_spec" | sed 's/[=@<>!].*//' | xargs)
            
            if [ "$VENV_TYPE" = "uv" ]; then
                uv pip install "$pkg_spec" 2>/dev/null
            else
                pip install "$pkg_spec" 2>/dev/null
            fi
            
            if [ $? -ne 0 ]; then
                # Check if package is already installed (possibly from Stage 1 as torch dependency)
                if [ "$VENV_TYPE" = "uv" ]; then
                    installed_version=$(uv pip show "$pkg_name" 2>/dev/null | grep -i "^version:" | cut -d':' -f2 | xargs)
                else
                    installed_version=$(pip show "$pkg_name" 2>/dev/null | grep -i "^version:" | cut -d':' -f2 | xargs)
                fi
                
                if [ -n "$installed_version" ]; then
                    echo "  WARNING: $pkg_spec unavailable, using installed $pkg_name==$installed_version"
                    FAILED_PYPI_PKGS+=("$pkg_name (using installed $installed_version)")
                else
                    echo ""
                    echo "  ERROR: Failed to install $pkg_spec and it's not installed."
                    read -p "  Continue anyway? [y/N]: " continue_choice
                    if [[ ! "$continue_choice" =~ ^[Yy]$ ]]; then
                        echo "Aborting."
                        deactivate
                        exit 1
                    fi
                    FAILED_PYPI_PKGS+=("$pkg_name (MISSING)")
                fi
            fi
        done
    fi
fi

# Summary of failed packages
if [ "${#FAILED_GIT_PKGS[@]}" -gt 0 ] || [ "${#FAILED_LOCAL_PKGS[@]}" -gt 0 ] || [ "${#FAILED_PYPI_PKGS[@]}" -gt 0 ]; then
    echo ""
    echo "============================================="
    echo "PACKAGE INSTALLATION WARNINGS"
    echo "============================================="
    if [ "${#FAILED_GIT_PKGS[@]}" -gt 0 ]; then
        echo "Git packages with issues:"
        for pkg in "${FAILED_GIT_PKGS[@]}"; do
            echo "  - $pkg"
        done
    fi
    if [ "${#FAILED_LOCAL_PKGS[@]}" -gt 0 ]; then
        echo "Local wheel packages with issues:"
        for pkg in "${FAILED_LOCAL_PKGS[@]}"; do
            echo "  - $pkg"
        done
    fi
    if [ "${#FAILED_PYPI_PKGS[@]}" -gt 0 ]; then
        echo "PyPI packages with issues:"
        for pkg in "${FAILED_PYPI_PKGS[@]}"; do
            echo "  - $pkg"
        done
    fi
    echo "============================================="
fi

echo "All Python dependencies installed."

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
    echo "Version from manifest: $ONNXRUNTIME_GPU_VERSION"
    echo "Index URL from manifest: $ONNXRUNTIME_GPU_INDEX_URL"
    echo ""
    
    # Handle different index sources
    if [ "$ONNXRUNTIME_GPU_INDEX_URL" = "pypi" ]; then
        # Original was from PyPI stable
        echo "Original installation was from PyPI (stable version)."
        echo ""
        echo "ONNX Runtime GPU installation options:"
        echo "  1) Install from PyPI (recommended - matches original)"
        echo "  2) Enter custom index URL (for nightly/special builds)"
        echo "  3) Skip installation"
        echo ""
        read -p "Choose [1/2/3]: " onnx_choice
        
        case "$onnx_choice" in
            1)
                echo ""
                echo "Installing $ONNXRUNTIME_GPU_VERSION from PyPI..."
                pip_install "$ONNXRUNTIME_GPU_VERSION" 2>/dev/null
                if [ $? -ne 0 ]; then
                    echo "Pinned version not found. Installing latest onnxruntime-gpu..."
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
                        echo "ONNX Runtime GPU installed successfully."
                    fi
                else
                    echo "ONNX Runtime GPU installed successfully."
                fi
                ;;
            2)
                echo ""
                echo "Known ONNX Runtime index URLs:"
                echo "  - CUDA 11: https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/onnxruntime-cuda-11/pypi/simple/"
                echo "  - CUDA 12: https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ORT-Nightly/pypi/simple/"
                echo "  - CUDA 13: https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ort-cuda-13-nightly/pypi/simple/"
                echo ""
                read -p "Enter index URL: " CUSTOM_ONNX_URL
                
                if [ -n "$CUSTOM_ONNX_URL" ]; then
                    USE_PRE_FLAG=""
                    if [[ "$CUSTOM_ONNX_URL" =~ nightly ]] || [[ "$CUSTOM_ONNX_URL" =~ Nightly ]]; then
                        USE_PRE_FLAG="--pre"
                    else
                        read -p "Is this a nightly/pre-release build? [y/N]: " is_pre
                        if [[ "$is_pre" =~ ^[Yy]$ ]]; then
                            USE_PRE_FLAG="--pre"
                        fi
                    fi
                    
                    echo "Installing onnxruntime-gpu from: $CUSTOM_ONNX_URL"
                    pip_install onnxruntime-gpu $USE_PRE_FLAG --index-url "$CUSTOM_ONNX_URL"
                    if [ $? -ne 0 ]; then
                        echo "WARNING: Failed to install onnxruntime-gpu from custom URL."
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
                    echo "No URL provided. Skipping."
                fi
                ;;
            *)
                echo "Skipping ONNX Runtime GPU installation."
                ;;
        esac
    elif [ -n "$ONNXRUNTIME_GPU_INDEX_URL" ] && [[ ! "$ONNXRUNTIME_GPU_INDEX_URL" =~ ^unknown ]]; then
        # Nightly/special index URL
        echo "ONNX Runtime GPU installation options:"
        echo "  1) Use manifest index URL (recommended)"
        echo "  2) Enter custom index URL"
        echo "  3) Stable from PyPI (may not have CUDA-specific version)"
        echo "  4) Skip installation"
        echo ""
        read -p "Choose [1/2/3/4]: " onnx_choice
        
        case "$onnx_choice" in
            1)
                echo ""
                echo "Using index URL from manifest: $ONNXRUNTIME_GPU_INDEX_URL"
                
                # Determine if it's a nightly/pre-release build based on URL
                USE_PRE_FLAG=""
                if [[ "$ONNXRUNTIME_GPU_INDEX_URL" =~ nightly ]] || [[ "$ONNXRUNTIME_GPU_INDEX_URL" =~ Nightly ]]; then
                    USE_PRE_FLAG="--pre"
                fi
                
                echo "Attempting pinned version: $ONNXRUNTIME_GPU_VERSION"
                
                # Try installing the pinned version first
                pip_install "$ONNXRUNTIME_GPU_VERSION" $USE_PRE_FLAG --index-url "$ONNXRUNTIME_GPU_INDEX_URL" 2>/dev/null
                if [ $? -ne 0 ]; then
                    echo "Pinned version not found (nightly builds are ephemeral)."
                    echo "Attempting to install latest onnxruntime-gpu..."
                    
                    pip_install onnxruntime-gpu $USE_PRE_FLAG --index-url "$ONNXRUNTIME_GPU_INDEX_URL"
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
                ;;
            2)
                echo ""
                echo "Known ONNX Runtime index URLs:"
                echo "  - CUDA 11: https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/onnxruntime-cuda-11/pypi/simple/"
                echo "  - CUDA 12: https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ORT-Nightly/pypi/simple/"
                echo "  - CUDA 13: https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ort-cuda-13-nightly/pypi/simple/"
                echo ""
                read -p "Enter index URL: " CUSTOM_ONNX_URL
                
                if [ -n "$CUSTOM_ONNX_URL" ]; then
                    USE_PRE_FLAG=""
                    if [[ "$CUSTOM_ONNX_URL" =~ nightly ]] || [[ "$CUSTOM_ONNX_URL" =~ Nightly ]]; then
                        USE_PRE_FLAG="--pre"
                    else
                        read -p "Is this a nightly/pre-release build? [y/N]: " is_pre
                        if [[ "$is_pre" =~ ^[Yy]$ ]]; then
                            USE_PRE_FLAG="--pre"
                        fi
                    fi
                    
                    echo "Attempting pinned version: $ONNXRUNTIME_GPU_VERSION"
                    
                    # Try pinned version first
                    pip_install "$ONNXRUNTIME_GPU_VERSION" $USE_PRE_FLAG --index-url "$CUSTOM_ONNX_URL" 2>/dev/null
                    if [ $? -ne 0 ]; then
                        echo "Pinned version not found. Attempting latest onnxruntime-gpu..."
                        
                        pip_install onnxruntime-gpu $USE_PRE_FLAG --index-url "$CUSTOM_ONNX_URL"
                        if [ $? -ne 0 ]; then
                            echo "WARNING: Failed to install onnxruntime-gpu from custom URL."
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
                else
                    echo "No URL provided. Skipping ONNX Runtime GPU installation."
                fi
                ;;
            3)
                echo ""
                echo "NOTE: PyPI stable version may not support your CUDA version."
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
            4)
                echo "Skipping ONNX Runtime GPU installation."
                ;;
            *)
                echo "Invalid choice. Skipping ONNX Runtime GPU installation."
                ;;
        esac
    else
        # No valid index URL in manifest - fallback to PyPI or skip
        echo "No valid ONNX Runtime index URL in manifest."
        echo "  1) Install stable from PyPI"
        echo "  2) Skip installation"
        echo ""
        read -p "Choose [1/2]: " onnx_choice
        
        case "$onnx_choice" in
            1)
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
            *)
                echo "Skipping ONNX Runtime GPU installation."
                ;;
        esac
    fi
else
    echo "Note: No ONNX Runtime GPU version specified in manifest. Skipping."
fi

echo "All Python dependencies installed."

# --- 5. Clone and Pin Custom Nodes ---
echo ""
echo "--- 5. Cloning and Pinning Custom Nodes ---"
CUSTOM_NODES_DIR="./custom_nodes"
mkdir -p "$CUSTOM_NODES_DIR"

# Get the list of custom node lines from manifest
CUSTOM_NODE_LINES=$(grep '|' "$SCRIPT_DIR/$MANIFEST_FILE" | grep -E '^[^-#]')
NODE_COUNT=$(echo "$CUSTOM_NODE_LINES" | grep -c '|' || echo "0")

if [ "$NODE_COUNT" -eq 0 ]; then
    echo "No custom nodes found in manifest."
elif [ "$PARALLEL_CLONES" -gt 0 ]; then
    # Parallel cloning mode
    echo "Using parallel cloning with $PARALLEL_CLONES workers..."
    echo "NOTE: Output may be interleaved. Errors are collected at the end."
    echo ""
    
    # Export function and variables for subshells
    export -f git_clone_and_checkout
    export CUSTOM_NODES_DIR
    
    # Create a temporary file for tracking failed clones
    FAILED_CLONES_FILE=$(mktemp)
    export FAILED_CLONES_FILE
    
    # Define a wrapper function for parallel execution
    clone_node_parallel() {
        local LINE="$1"
        local REPO_URL=$(echo "$LINE" | awk -F '|' '{print $2}' | xargs)
        local COMMIT_HASH=$(echo "$LINE" | awk -F '|' '{print $3}' | xargs)
        local NODE_NAME=$(echo "$LINE" | awk -F '|' '{print $1}' | xargs)
        
        # Check for sentinel values
        if [[ "$COMMIT_HASH" == "CLONE_FAILED" || "$COMMIT_HASH" == "NO_COMMIT_FOUND_BEFORE_DATE" || "$COMMIT_HASH" == "NOT_INSTALLED_LOCALLY" ]]; then
            echo "   -> SKIPPED $NODE_NAME: Manifest reports $COMMIT_HASH"
            return 0
        fi
        
        local NODE_CLONE_PATH="$CUSTOM_NODES_DIR/$NODE_NAME"
        
        # Execute clone and checkout, capture result
        if ! git_clone_and_checkout "$REPO_URL" "$COMMIT_HASH" "$NODE_NAME" "$NODE_CLONE_PATH" 2>&1; then
            echo "$NODE_NAME" >> "$FAILED_CLONES_FILE"
        fi
    }
    export -f clone_node_parallel
    
    # Run clones in parallel using xargs
    echo "$CUSTOM_NODE_LINES" | xargs -P "$PARALLEL_CLONES" -I {} bash -c 'clone_node_parallel "$@"' _ {}
    
    # Check for failures
    if [ -s "$FAILED_CLONES_FILE" ]; then
        echo ""
        echo "============================================="
        echo "WARNING: Some nodes failed to clone:"
        cat "$FAILED_CLONES_FILE" | while read name; do
            echo "  - $name"
        done
        echo "============================================="
    fi
    rm -f "$FAILED_CLONES_FILE"
else
    # Sequential cloning (default)
    echo "$CUSTOM_NODE_LINES" | while read LINE; do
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
fi

# --- 6. Post-Rebuild Verification ---
echo ""
echo "--- 6. Post-Rebuild Verification ---"

# Run pip check to detect dependency issues
echo "Running dependency check..."
if [ "$VENV_TYPE" = "uv" ]; then
    PIP_CHECK_OUTPUT=$(uv pip check 2>&1)
    PIP_CHECK_STATUS=$?
else
    PIP_CHECK_OUTPUT=$(pip check 2>&1)
    PIP_CHECK_STATUS=$?
fi

if [ $PIP_CHECK_STATUS -ne 0 ]; then
    echo ""
    echo "============================================="
    echo "WARNING: Dependency issues detected!"
    echo "============================================="
    echo "$PIP_CHECK_OUTPUT"
    echo "============================================="
    echo ""
    echo "Your environment has some dependency conflicts."
    echo "This may or may not cause issues during runtime."
else
    echo "Dependency check passed. No issues found."
fi

# --- 7. Final Steps ---
echo ""
echo "============================================="
echo "REBUILD COMPLETE"
echo "============================================="
echo ""
echo "Your ComfyUI environment is rebuilt in: $COMFYUI_DIR"
echo ""
echo "To run ComfyUI:"
echo "  cd $COMFYUI_DIR"
echo "  source .venv/bin/activate"
echo "  python main.py"
echo ""

# Summary of any issues
if [ "${#FAILED_GIT_PKGS[@]}" -gt 0 ] || [ "${#FAILED_LOCAL_PKGS[@]}" -gt 0 ] || [ "${#FAILED_PYPI_PKGS[@]}" -gt 0 ] || [ $PIP_CHECK_STATUS -ne 0 ]; then
    echo "NOTE: There were some warnings during rebuild. Review above for details."
fi

deactivate

# END

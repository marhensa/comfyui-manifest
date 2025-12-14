#!/bin/bash

# ==============================================================================
# manifest.sh (API Version)
#
# DESCRIPTION:
#   Generates a reproducibility manifest for a ComfyUI installation.
#   This version uses the GitHub API for speed, avoiding slow git clones.
#
# PREREQUISITES:
#   - `curl`: For making web requests.
#   - `jq`: For parsing JSON responses from the API.
#   (Install on Debian/Ubuntu: sudo apt-get install curl jq)
#   (Install on Fedora/CentOS: sudo dnf install curl jq)
# ==============================================================================

# ==============================================================================
# CONFIGURATION SECTION
# ==============================================================================

# --- REQUIRED ---
# The absolute root path of your ComfyUI installation.
COMFYUI_ROOT_PATH="ComfyUI"

# Check if ComfyUI folder exists, if not prompt for path
if [ ! -d "$COMFYUI_ROOT_PATH" ]; then
    echo "ComfyUI folder not found at: $COMFYUI_ROOT_PATH"
    read -p "Enter the full path to your ComfyUI installation: " COMFYUI_ROOT_PATH
    
    # Expand ~ to home directory
    COMFYUI_ROOT_PATH="${COMFYUI_ROOT_PATH/#\~/$HOME}"
    
    if [ ! -d "$COMFYUI_ROOT_PATH" ]; then
        echo "ERROR: Directory not found: $COMFYUI_ROOT_PATH"
        exit 1
    fi
fi

# Detect virtual environment type and path
detect_venv() {
    local venv_dir=""
    
    # Check for .venv first (common for both uv and modern pip)
    if [ -d "$COMFYUI_ROOT_PATH/.venv" ]; then
        venv_dir="$COMFYUI_ROOT_PATH/.venv"
    # Check for standard venv folder
    elif [ -d "$COMFYUI_ROOT_PATH/venv" ]; then
        venv_dir="$COMFYUI_ROOT_PATH/venv"
    else
        # No venv found
        return 1
    fi
    
    VENV_PATH="$venv_dir"
    
    # Determine if it's uv or pip
    # uv creates a specific marker in pyvenv.cfg or we can check if uv works with it
    if command -v uv &> /dev/null && uv pip list --python "$VENV_PATH/bin/python" &> /dev/null 2>&1; then
        VENV_TYPE="uv"
    else
        VENV_TYPE="pip"
    fi
    
    return 0
}

# Detect and set venv
if ! detect_venv; then
    echo ""
    echo "ERROR: No virtual environment found."
    echo "Looked for: $COMFYUI_ROOT_PATH/.venv or $COMFYUI_ROOT_PATH/venv"
    echo ""
    echo "Please ensure ComfyUI has a virtual environment set up."
    exit 1
fi

echo "Detected virtual environment: $VENV_PATH (type: $VENV_TYPE)"

# TARGET DATE FOR VERSION PINNING (will be set interactively)
TARGET_DATE=""

# --- HIGHLY RECOMMENDED ---
# To avoid GitHub API rate limits (60 requests/hour), create a Personal Access Token (PAT)
# with `public_repo` scope and paste it here. If left empty, the script may fail if you
# have many nodes.
# See: https://github.com/settings/tokens/new?scopes=public_repo
# --- Load GitHub API Token from .env file if it exists ---
GITHUB_API_TOKEN="" # e.g., "ghp_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
if [ -f "./.env" ]; then
    # Use `set -a` to export all variables read from the file
    set -a
    source "./.env"
    set +a
fi

# Predefined custom nodes list file
CUSTOM_NODES_FILE="output_custom-nodes.txt"

# Output filenames
MANIFEST_FILE="output_manifest.txt"
LOCK_FILE="output_packages.txt"
MANIFEST_PATH="./$MANIFEST_FILE"
LOCK_PATH="./$LOCK_FILE"

# ONNX Runtime GPU configuration
# Note: The actual index URL is now auto-detected based on CUDA version during manifest generation

# Pinning mode flag (set by prompt_pinning_date)
USE_CURRENT_COMMITS=false

# ==============================================================================
# FUNCTIONS
# ==============================================================================

# Function to get commit date from a git repository
get_repo_commit_date() {
    local repo_path="$1"
    if [ -d "$repo_path/.git" ]; then
        git -C "$repo_path" log -1 --format="%ci" 2>/dev/null
    fi
}

# Function to get current HEAD commit from a local git repository
get_local_head_commit() {
    local repo_path="$1"
    if [ -d "$repo_path/.git" ]; then
        git -C "$repo_path" rev-parse HEAD 2>/dev/null
    fi
}

# Function to get current HEAD commit from a URL by checking local custom_nodes folder
get_local_commit_for_url() {
    local repo_url="$1"
    local node_name=$(basename "$repo_url" .git)
    local node_path="$COMFYUI_ROOT_PATH/custom_nodes/$node_name"
    
    if [ -d "$node_path/.git" ]; then
        git -C "$node_path" rev-parse HEAD 2>/dev/null
    fi
}

# Function to get commit hash before a target date from local git repo
get_local_commit_by_date() {
    local repo_path="$1"
    local target_date="$2"
    
    if [ -d "$repo_path/.git" ]; then
        git -C "$repo_path" log --before="$target_date" -1 --format="%H" 2>/dev/null
    fi
}

# Function to get commit hash before a target date for a URL (checks local first)
get_commit_for_url_by_date() {
    local repo_url="$1"
    local target_date="$2"
    local node_name=$(basename "$repo_url" .git)
    local node_path="$COMFYUI_ROOT_PATH/custom_nodes/$node_name"
    
    # Try local git first (works with any git source: GitHub, Codeberg, GitLab, etc.)
    if [ -d "$node_path/.git" ]; then
        local local_commit=$(get_local_commit_by_date "$node_path" "$target_date")
        if [ -n "$local_commit" ]; then
            echo "$local_commit"
            return 0
        fi
    fi
    
    # Fallback to GitHub API if local not available and it's a GitHub URL
    if [[ "$repo_url" == *"github.com"* ]]; then
        get_commit_hash_from_api "$repo_url" "$target_date"
        return $?
    fi
    
    # No local repo and not GitHub - can't determine commit
    echo "null"
    return 1
}

# Function to detect newest commit date from all repos
detect_newest_commit_date() {
    local custom_nodes_dir="$COMFYUI_ROOT_PATH/custom_nodes"
    NEWEST_DATE=""
    NEWEST_REPO=""
    
    declare -A REPO_DATES
    
    echo ""
    echo "Scanning repositories for commit dates..."
    echo ""
    
    # Check ComfyUI core
    local core_date=$(get_repo_commit_date "$COMFYUI_ROOT_PATH")
    if [ -n "$core_date" ]; then
        REPO_DATES["ComfyUI"]="$core_date"
        printf "  %-35s %s\n" "ComfyUI:" "$core_date"
        NEWEST_DATE="$core_date"
        NEWEST_REPO="ComfyUI"
    fi
    
    # Check all custom nodes
    if [ -d "$custom_nodes_dir" ]; then
        for node_dir in "$custom_nodes_dir"/*/; do
            [ -d "$node_dir" ] || continue
            
            local node_name=$(basename "$node_dir")
            [[ "$node_name" == __* ]] && continue
            
            local node_date=$(get_repo_commit_date "$node_dir")
            if [ -n "$node_date" ]; then
                REPO_DATES["$node_name"]="$node_date"
                
                # Compare dates (lexicographic comparison works for ISO format)
                if [[ "$node_date" > "$NEWEST_DATE" ]]; then
                    NEWEST_DATE="$node_date"
                    NEWEST_REPO="$node_name"
                fi
                
                printf "  %-35s %s\n" "$node_name:" "$node_date"
            fi
        done
    fi
    
    if [ -n "$NEWEST_DATE" ]; then
        echo ""
        echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        printf "  %-35s %s  ← newest\n" "$NEWEST_REPO:" "$NEWEST_DATE"
        echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    fi
}

# Function to prompt user for pinning date
prompt_pinning_date() {
    echo ""
    echo "============================================="
    echo "SET PINNING DATE"
    echo "============================================="
    echo ""
    echo "The pinning date determines which commit versions will be used."
    echo "All repos will be pinned to their latest commit ON or BEFORE this date."
    echo ""
    echo "Options:"
    echo "  1) Pin to current commits (capture exact state, no date-based lookup)"
    echo "  2) Auto-detect from local repos (uses newest commit date found in source folder)"
    echo "  3) Use current date/time"
    echo "  4) Enter custom date/time"
    echo ""
    read -p "Choose [1/2/3/4]: " date_choice
    
    case "$date_choice" in
        1)
            # Pin to current commits - no date-based lookup
            USE_CURRENT_COMMITS=true
            TARGET_DATE="CURRENT_COMMITS"
            echo ""
            echo "Will pin each repository to its current HEAD commit."
            echo "This captures the exact state of your installation."
            ;;
        2)
            detect_newest_commit_date
            
            if [ -z "$NEWEST_DATE" ]; then
                echo ""
                echo "ERROR: Could not detect any commit dates."
                echo "Falling back to current date/time."
                TARGET_DATE=$(date '+%Y-%m-%d %H:%M:%S %z')
                USE_CURRENT_COMMITS=false
            else
                echo ""
                read -p "Use '$NEWEST_DATE' for pinning? [Y/n]: " confirm_date
                
                if [[ "$confirm_date" =~ ^[Nn]$ ]]; then
                    echo ""
                    echo "Options:"
                    echo "  1) Use current date/time instead"
                    echo "  2) Enter custom date/time"
                    echo ""
                    read -p "Choose [1/2]: " alt_choice
                    
                    case "$alt_choice" in
                        1)
                            TARGET_DATE=$(date '+%Y-%m-%d %H:%M:%S %z')
                            ;;
                        2)
                            echo ""
                            echo "Enter date in format: YYYY-MM-DD HH:MM:SS +ZZZZ"
                            echo "Example: $(date '+%Y-%m-%d %H:%M:%S %z')"
                            read -p "Date: " TARGET_DATE
                            ;;
                        *)
                            TARGET_DATE=$(date '+%Y-%m-%d %H:%M:%S %z')
                            ;;
                    esac
                else
                    TARGET_DATE="$NEWEST_DATE"
                fi
                USE_CURRENT_COMMITS=false
            fi
            ;;
        3)
            TARGET_DATE=$(date '+%Y-%m-%d %H:%M:%S %z')
            USE_CURRENT_COMMITS=false
            ;;
        4)
            echo ""
            echo "Enter date in format: YYYY-MM-DD HH:MM:SS +ZZZZ"
            echo "Example: $(date '+%Y-%m-%d %H:%M:%S %z')"
            read -p "Date: " TARGET_DATE
            USE_CURRENT_COMMITS=false
            ;;
        *)
            echo "Invalid choice. Using current date/time."
            TARGET_DATE=$(date '+%Y-%m-%d %H:%M:%S %z')
            USE_CURRENT_COMMITS=false
            ;;
    esac
    
    echo ""
    echo "Pinning date set to: $TARGET_DATE"
}

# Function to load custom node URLs from file
load_custom_nodes_from_file() {
    local file="$1"
    CUSTOM_NODE_URLS=()
    
    if [ ! -f "$file" ]; then
        echo "ERROR: Custom nodes file not found: $file" >&2
        return 1
    fi
    
    while IFS= read -r line || [ -n "$line" ]; do
        # Skip empty lines and comments
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        # Trim whitespace
        line=$(echo "$line" | xargs)
        [ -n "$line" ] && CUSTOM_NODE_URLS+=("$line")
    done < "$file"
    
    echo "Loaded ${#CUSTOM_NODE_URLS[@]} custom node URLs from $file"
}

# Function to detect custom nodes from ComfyUI installation
detect_custom_nodes_from_installation() {
    local custom_nodes_dir="$COMFYUI_ROOT_PATH/custom_nodes"
    DETECTED_NODE_URLS=()
    DETECTED_NODE_NAMES=()
    FAILED_DETECTIONS=()
    
    if [ ! -d "$custom_nodes_dir" ]; then
        echo "ERROR: custom_nodes directory not found at $custom_nodes_dir" >&2
        return 1
    fi
    
    echo ""
    echo "Scanning $custom_nodes_dir for git repositories..."
    echo ""
    
    for node_dir in "$custom_nodes_dir"/*/; do
        [ -d "$node_dir" ] || continue
        
        local node_name=$(basename "$node_dir")
        
        # Skip __pycache__ and other non-node directories
        [[ "$node_name" == __* ]] && continue
        
        # Check if it's a git repository
        if [ -d "$node_dir/.git" ]; then
            local remote_url=$(git -C "$node_dir" remote get-url origin 2>/dev/null)
            
            if [ -n "$remote_url" ]; then
                DETECTED_NODE_URLS+=("$remote_url")
                DETECTED_NODE_NAMES+=("$node_name")
            else
                FAILED_DETECTIONS+=("$node_name (no remote URL)")
            fi
        else
            FAILED_DETECTIONS+=("$node_name (not a git repo)")
        fi
    done
}

# Function to save detected nodes to file
save_detected_nodes_to_file() {
    local target_file="$1"
    
    echo "# ComfyUI Custom Nodes List" > "$target_file"
    echo "# Auto-generated on $(date)" >> "$target_file"
    echo "# One GitHub URL per line" >> "$target_file"
    echo "" >> "$target_file"
    
    for url in "${DETECTED_NODE_URLS[@]}"; do
        echo "$url" >> "$target_file"
    done
    
    echo "Saved ${#DETECTED_NODE_URLS[@]} custom node URLs to $target_file"
}

# Function to prompt for saving detected nodes
prompt_save_detected_nodes() {
    echo ""
    read -p "Save detected list to file for future use? [y/N]: " save_choice
    
    if [[ "$save_choice" =~ ^[Yy]$ ]]; then
        if [ -f "$CUSTOM_NODES_FILE" ]; then
            echo ""
            echo "File '$CUSTOM_NODES_FILE' already exists."
            echo "  1) Replace existing file"
            echo "  2) Save with a different name"
            echo "  3) Don't save"
            echo ""
            read -p "Choose [1/2/3]: " overwrite_choice
            
            case "$overwrite_choice" in
                1)
                    save_detected_nodes_to_file "$CUSTOM_NODES_FILE"
                    ;;
                2)
                    read -p "Enter new filename: " new_filename
                    if [ -n "$new_filename" ]; then
                        save_detected_nodes_to_file "$new_filename"
                    else
                        echo "No filename provided. Skipping save."
                    fi
                    ;;
                3|*)
                    echo "Skipping save."
                    ;;
            esac
        else
            save_detected_nodes_to_file "$CUSTOM_NODES_FILE"
        fi
    fi
}

# Function to display detected nodes and get user confirmation
prompt_custom_nodes_source() {
    echo ""
    echo "How would you like to specify custom nodes?"
    echo "  1) Auto-detect from ComfyUI/custom_nodes/ folder"
    echo "  2) Use predefined list from $CUSTOM_NODES_FILE"
    echo ""
    read -p "Choose [1/2]: " nodes_choice
    
    case "$nodes_choice" in
        1)
            detect_custom_nodes_from_installation
            
            echo ""
            echo "============================================="
            echo "DETECTED CUSTOM NODES (${#DETECTED_NODE_URLS[@]} found)"
            echo "============================================="
            
            for i in "${!DETECTED_NODE_URLS[@]}"; do
                echo "  ✓ ${DETECTED_NODE_NAMES[$i]}"
                echo "    ${DETECTED_NODE_URLS[$i]}"
            done
            
            if [ ${#FAILED_DETECTIONS[@]} -gt 0 ]; then
                echo ""
                echo "============================================="
                echo "FAILED TO DETECT (${#FAILED_DETECTIONS[@]} nodes)"
                echo "============================================="
                echo "These nodes will NOT be included in the manifest:"
                for failed in "${FAILED_DETECTIONS[@]}"; do
                    echo "  ✗ $failed"
                done
                echo ""
                echo "Note: ComfyUI Manager sometimes removes git info or renames folders."
                echo "You may need to manually add these to $CUSTOM_NODES_FILE"
            fi
            
            echo ""
            echo "Options:"
            echo "  1) Continue with detected list (${#DETECTED_NODE_URLS[@]} nodes)"
            echo "  2) Use predefined list from $CUSTOM_NODES_FILE instead"
            echo "  3) Cancel and abort"
            echo ""
            read -p "Choose [1/2/3]: " confirm_choice
            
            case "$confirm_choice" in
                1)
                    CUSTOM_NODE_URLS=("${DETECTED_NODE_URLS[@]}")
                    echo "Using detected custom nodes list."
                    prompt_save_detected_nodes
                    ;;
                2)
                    # Check if predefined file exists
                    if [ ! -f "$CUSTOM_NODES_FILE" ]; then
                        echo ""
                        echo "File '$CUSTOM_NODES_FILE' not found."
                        echo "  1) Create it now (save detected list as $CUSTOM_NODES_FILE)"
                        echo "  2) Go back to previous menu"
                        echo ""
                        read -p "Choose [1/2]: " create_choice
                        
                        case "$create_choice" in
                            1)
                                save_detected_nodes_to_file "$CUSTOM_NODES_FILE"
                                load_custom_nodes_from_file "$CUSTOM_NODES_FILE"
                                ;;
                            2|*)
                                prompt_custom_nodes_source
                                return
                                ;;
                        esac
                    else
                        load_custom_nodes_from_file "$CUSTOM_NODES_FILE"
                    fi
                    ;;
                3)
                    echo ""
                    echo "============================================="
                    echo "PROCESS ABORTED"
                    echo "============================================="
                    echo "Manifest generation was cancelled."
                    echo "No files were modified."
                    deactivate 2>/dev/null
                    exit 1
                    ;;
                *)
                    echo "Invalid choice. Aborting."
                    deactivate 2>/dev/null
                    exit 1
                    ;;
            esac
            ;;
        2)
            # Check if predefined file exists
            if [ ! -f "$CUSTOM_NODES_FILE" ]; then
                echo ""
                echo "File '$CUSTOM_NODES_FILE' not found."
                echo ""
                echo "Please create '$CUSTOM_NODES_FILE' with one GitHub URL per line,"
                echo "or choose option 1 to auto-detect from your installation."
                echo ""
                echo "  1) Go back to previous menu"
                echo "  2) Cancel and abort"
                echo ""
                read -p "Choose [1/2]: " missing_choice
                
                case "$missing_choice" in
                    1)
                        prompt_custom_nodes_source
                        return
                        ;;
                    2|*)
                        echo ""
                        echo "============================================="
                        echo "PROCESS ABORTED"
                        echo "============================================="
                        echo "Please create '$CUSTOM_NODES_FILE' and try again."
                        deactivate 2>/dev/null
                        exit 1
                        ;;
                esac
            else
                load_custom_nodes_from_file "$CUSTOM_NODES_FILE"
            fi
            ;;
        *)
            echo "Invalid choice. Please try again."
            prompt_custom_nodes_source
            return
            ;;
    esac
}

# Function to get the last commit hash before a target date using the GitHub API
get_commit_hash_from_api() {
    local repo_url=$1
    local target_date=$2
    
    # Extract owner/repo from URL like "https://github.com/owner/repo.git"
    local owner_repo
    owner_repo=$(echo "$repo_url" | sed -n 's|.*github\.com/\([^/]\+/[^/.]\+\).*|\1|p')
    if [ -z "$owner_repo" ]; then
        echo "ERROR: Could not parse owner/repo from URL: $repo_url" >&2
        return 1
    fi
    
    # Format date to ISO 8601 format for the API
    local iso_date
    iso_date=$(date -u -d "$target_date" '+%Y-%m-%dT%H:%M:%SZ')
    
    local api_url="https://api.github.com/repos/${owner_repo}/commits?until=${iso_date}&per_page=1"
    
    local headers=(-H "Accept: application/vnd.github.v3+json")
    if [ -n "$GITHUB_API_TOKEN" ]; then
        headers+=(-H "Authorization: Bearer $GITHUB_API_TOKEN")
    fi
    
    # Use curl to call the API, and jq to parse the 'sha' from the first result
    # The 'jq' part will output 'null' (as a string) if no commit is found.
    curl -s "${headers[@]}" "$api_url" | jq -r '.[0].sha // "null"'
    # curl -s "${headers[@]}" "$api_url" | jq -r 'if type == "array" and length > 0 then .[0].sha else "null" end'
}

# ==============================================================================
# EXECUTION SECTION
# ==============================================================================

echo "--- ComfyUI Environment Snapshot Script (API Version) ---"

# --- 1. Basic Setup and Validation ---
if ! command -v git &> /dev/null; then
    echo "ERROR: 'git' is required but not installed. Please install git and try again."
    exit 1
fi
if ! command -v jq &> /dev/null || ! command -v curl &> /dev/null; then
    echo "ERROR: 'jq' and 'curl' are required. Please install them and try again."
    exit 1
fi
if [ ! -d "$VENV_PATH" ]; then
    echo "ERROR: Virtual environment not found at $VENV_PATH"
    exit 1
fi
source "$VENV_PATH/bin/activate"
echo "Activated virtual environment: $VENV_PATH (type: $VENV_TYPE)"

# --- Pre-manifest Health Check ---
echo ""
echo "--- Running Environment Health Check ---"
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
    echo "Your environment has unresolved dependency conflicts."
    echo "The manifest will still be created, but rebuilding may have issues."
    echo ""
    read -p "Continue anyway? [Y/n]: " health_choice
    if [[ "$health_choice" =~ ^[Nn]$ ]]; then
        echo "Aborting. Please fix dependency issues first."
        deactivate
        exit 1
    fi
    echo "Continuing with manifest generation..."
else
    echo "Environment health check passed. No dependency issues found."
fi

# --- 2. Select Pinning Date ---
echo ""
prompt_pinning_date
echo ""
if [ "$USE_CURRENT_COMMITS" = true ]; then
    echo "Mode: Pin to current commits (exact state capture)"
else
    echo "Target Pinning Date: $TARGET_DATE"
fi

# --- 3. Initialize Manifest File ---
echo "# ComfyUI Reproducibility Manifest" > "$MANIFEST_PATH"
echo "Generated on: $(date)" >> "$MANIFEST_PATH"
echo "VENV_TYPE: $VENV_TYPE" >> "$MANIFEST_PATH"
if [ "$USE_CURRENT_COMMITS" = true ]; then
    echo "Pinning Mode: Current commits (exact state of installation)" >> "$MANIFEST_PATH"
else
    echo "Pinned Commit Date (Latest acceptable commit): $TARGET_DATE" >> "$MANIFEST_PATH"
fi
echo "" >> "$MANIFEST_PATH"

# --- 4. Capture Python Version ---
echo "--- Capturing Python Version ---"
PYTHON_VERSION=$(python -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}")')
echo "PYTHON_VERSION: $PYTHON_VERSION" >> "$MANIFEST_PATH"
echo "Python Version captured: $PYTHON_VERSION"
echo "" >> "$MANIFEST_PATH"

# --- 5. Capture ComfyUI Core Commit ---
echo "--- Capturing ComfyUI Core Commit ---"
COMFYUI_URL=$(git -C "$COMFYUI_ROOT_PATH" remote get-url origin 2>/dev/null || echo "https://github.com/comfyanonymous/ComfyUI.git")

if [ "$USE_CURRENT_COMMITS" = true ]; then
    # Use current local HEAD commit
    COMFYUI_COMMIT=$(get_local_head_commit "$COMFYUI_ROOT_PATH")
    if [ -z "$COMFYUI_COMMIT" ]; then
        echo "ERROR: Could not get current HEAD commit for ComfyUI."
        COMFYUI_COMMIT="UNKNOWN_HEAD"
    fi
    echo "ComfyUI core captured at current commit: $COMFYUI_COMMIT"
else
    # Use date-based API lookup
    COMFYUI_COMMIT=$(get_commit_hash_from_api "$COMFYUI_URL" "$TARGET_DATE")
    
    if [[ -z "$COMFYUI_COMMIT" || "$COMFYUI_COMMIT" == "null" ]]; then
        echo "Warning: ComfyUI core commit could not be pinned via API. Using current local HEAD as fallback."
        COMFYUI_COMMIT=$(git -C "$COMFYUI_ROOT_PATH" rev-parse HEAD 2>/dev/null || echo "UNKNOWN_HEAD")
    fi
    echo "ComfyUI core pinned to commit: $COMFYUI_COMMIT"
fi

echo "COMFYUI_CORE_REPO: $COMFYUI_URL" >> "$MANIFEST_PATH"
echo "COMFYUI_CORE_COMMIT: $COMFYUI_COMMIT" >> "$MANIFEST_PATH"
echo "" >> "$MANIFEST_PATH"

# --- 6. Select Custom Nodes Source ---
echo "--- Selecting Custom Nodes Source ---"
prompt_custom_nodes_source

# --- 7. Pin Custom Node Commits ---
echo ""
if [ "$USE_CURRENT_COMMITS" = true ]; then
    echo "--- Capturing Custom Node Commits (current HEAD) ---"
else
    echo "--- Pinning Custom Node Commits (local git + GitHub API fallback) ---"
fi
echo "CUSTOM_NODES:" >> "$MANIFEST_PATH"
echo "# Format: <node_name> | <git_repo_url> | <commit_hash>" >> "$MANIFEST_PATH"
echo "-----------------------------------------------------" >> "$MANIFEST_PATH"

for REPO_URL in "${CUSTOM_NODE_URLS[@]}"; do
    NODE_NAME=$(basename "$REPO_URL" .git)
    echo "-> Checking $NODE_NAME..."
    
    if [ "$USE_CURRENT_COMMITS" = true ]; then
        # Use current local HEAD commit
        PINNED_COMMIT=$(get_local_commit_for_url "$REPO_URL")
        
        if [ -n "$PINNED_COMMIT" ]; then
            echo "$NODE_NAME | $REPO_URL | $PINNED_COMMIT" >> "$MANIFEST_PATH"
            echo "   ... Captured current commit: $PINNED_COMMIT"
        else
            echo "$NODE_NAME | $REPO_URL | NOT_INSTALLED_LOCALLY" >> "$MANIFEST_PATH"
            echo "   Warning: Node not found in local installation."
        fi
    else
        # Use date-based lookup (local git first, GitHub API fallback)
        PINNED_COMMIT=$(get_commit_for_url_by_date "$REPO_URL" "$TARGET_DATE")
    
        if [[ -n "$PINNED_COMMIT" && "$PINNED_COMMIT" != "null" ]]; then
            echo "$NODE_NAME | $REPO_URL | $PINNED_COMMIT" >> "$MANIFEST_PATH"
            echo "   ... Pinned successfully to $PINNED_COMMIT"
        else
            echo "$NODE_NAME | $REPO_URL | NO_COMMIT_FOUND_BEFORE_DATE" >> "$MANIFEST_PATH"
            echo "   Warning: No commit found before $TARGET_DATE for $NODE_NAME."
        fi
    fi
done

# --- 8. Generate Lock File (All Python Dependencies) ---
echo "" >> "$MANIFEST_PATH"
echo "--- Generating Lock File (All Dependencies) ---"

# First, freeze all packages to a temp file
TEMP_LOCK=$(mktemp)

# Use appropriate freeze command based on venv type
if [ "$VENV_TYPE" = "uv" ]; then
    uv pip freeze > "$TEMP_LOCK"
    FREEZE_STATUS=$?
else
    pip freeze > "$TEMP_LOCK"
    FREEZE_STATUS=$?
fi

if [ $FREEZE_STATUS -ne 0 ]; then
    echo "ERROR: Failed to run 'pip freeze'."
    rm -f "$TEMP_LOCK"
else
    # Extract CUDA tag from torch version (e.g., cu130 from torch==2.9.1+cu130)
    PYTORCH_TAG=$(grep -E '^torch==' "$TEMP_LOCK" | head -n 1 | awk -F'+' '{print $2}')
    TORCH_VERSION=$(grep -E '^torch==' "$TEMP_LOCK" | head -n 1)
    
    if [ -n "$PYTORCH_TAG" ]; then
        # Detect if it's a nightly/dev version or stable
        if [[ "$TORCH_VERSION" =~ \.dev ]]; then
            # Nightly version - use nightly URL
            PYTORCH_INDEX_URL="https://download.pytorch.org/whl/nightly/$PYTORCH_TAG"
            PYTORCH_IS_NIGHTLY="true"
            echo "Detected nightly PyTorch version"
        else
            # Stable version
            PYTORCH_INDEX_URL="https://download.pytorch.org/whl/$PYTORCH_TAG"
            PYTORCH_IS_NIGHTLY="false"
        fi
        
        echo "CUDA_VERSION: $PYTORCH_TAG" >> "$MANIFEST_PATH"
        echo "PYTORCH_INDEX_URL: $PYTORCH_INDEX_URL" >> "$MANIFEST_PATH"
        echo "PYTORCH_IS_NIGHTLY: $PYTORCH_IS_NIGHTLY" >> "$MANIFEST_PATH"
        echo "Captured CUDA version: $PYTORCH_TAG"
        echo "Captured PyTorch index URL: $PYTORCH_INDEX_URL"
        echo "PyTorch is nightly: $PYTORCH_IS_NIGHTLY"
    else
        echo "CUDA_VERSION: none" >> "$MANIFEST_PATH"
        echo "PYTORCH_INDEX_URL: none" >> "$MANIFEST_PATH"
        echo "PYTORCH_IS_NIGHTLY: false" >> "$MANIFEST_PATH"
        echo "No CUDA tag detected in torch version."
    fi
    
    # Extract and record onnxruntime-gpu version and detect proper index URL
    ONNXRUNTIME_GPU_VERSION=$(grep -E '^onnxruntime-gpu==' "$TEMP_LOCK" | head -n 1)
    if [ -n "$ONNXRUNTIME_GPU_VERSION" ]; then
        echo "ONNXRUNTIME_GPU: $ONNXRUNTIME_GPU_VERSION" >> "$MANIFEST_PATH"
        
        # Detect if it's a nightly/dev version or stable from PyPI
        if [[ "$ONNXRUNTIME_GPU_VERSION" =~ \.dev ]]; then
            # Nightly version - detect appropriate index URL based on CUDA version
            echo "Detected nightly/dev version of onnxruntime-gpu"
            if [ -n "$PYTORCH_TAG" ]; then
                CUDA_MAJOR=$(echo "$PYTORCH_TAG" | sed 's/cu//' | cut -c1-2)
                case "$CUDA_MAJOR" in
                    11)
                        DETECTED_ONNX_INDEX="https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/onnxruntime-cuda-11/pypi/simple/"
                        ;;
                    12)
                        DETECTED_ONNX_INDEX="https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ORT-Nightly/pypi/simple/"
                        ;;
                    13)
                        DETECTED_ONNX_INDEX="https://aiinfra.pkgs.visualstudio.com/PublicPackages/_packaging/ort-cuda-13-nightly/pypi/simple/"
                        ;;
                    *)
                        DETECTED_ONNX_INDEX="unknown-cuda-version"
                        ;;
                esac
            else
                DETECTED_ONNX_INDEX="unknown-no-cuda"
            fi
        else
            # Stable version - installed from PyPI
            echo "Detected stable version of onnxruntime-gpu (from PyPI)"
            DETECTED_ONNX_INDEX="pypi"
        fi
        
        echo "ONNXRUNTIME_GPU_INDEX_URL: $DETECTED_ONNX_INDEX" >> "$MANIFEST_PATH"
        echo "Captured onnxruntime-gpu version: $ONNXRUNTIME_GPU_VERSION"
        echo "Detected ONNX Runtime index: $DETECTED_ONNX_INDEX"
    fi
    
    echo "PYTHON_PACKAGES_LOCK_FILE: $LOCK_FILE" >> "$MANIFEST_PATH"
    
    # Generate lock file WITHOUT the comment (clean package list only)
    # Exclude onnxruntime and onnxruntime-gpu from lock file (installed separately)
    grep -v -E '^onnxruntime(-gpu)?==' "$TEMP_LOCK" > "$LOCK_PATH"
    echo "Successfully generated lock file: $(pwd)/$LOCK_FILE"
    
    rm -f "$TEMP_LOCK" 2>/dev/null
fi

# --- 9. Cleanup ---
deactivate
echo "Deactivated virtual environment."
echo ""
echo "============================================="
echo "SNAPSHOT COMPLETE"
echo "============================================="
echo ""
echo "Generated files:"
echo "  - $(pwd)/$MANIFEST_FILE"
echo "  - $(pwd)/$LOCK_FILE"
if [ -f "$(pwd)/$CUSTOM_NODES_FILE" ]; then
    echo "  - $(pwd)/$CUSTOM_NODES_FILE"
fi
echo ""
echo "To restore on another machine or folder:"
echo "  1. Copy these files to the target location"
echo "  2. Run: ./rebuild.sh"
echo ""

# END

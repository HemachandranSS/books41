#!/usr/bin/env bash
# Split PDFs from tmp/, upload to the current booksN GitHub repo, and roll over
# to booksN+1 when the repo reaches the size cap.
# When a repo is filled, publish its main branch on GitHub Pages.
# If one book's split is too large for the current repo, move that book to the
# next repo. A repo that contains only that one large book is allowed.
# After leftovers move to the next repo, remove the filled local repo folder.
# The GitHub repository stays published.
#
# Place source PDFs directly in tmp/ (not in a subdirectory).
# tmp subdirectories are a buffer: they are left alone unless tmp/ has no PDFs,
# in which case buffer PDFs are moved into tmp/ and then processed.
# Before splitting, strip the _OceanofPDF.com_ filename prefix and redact
# OceanofPDF.com watermarks from the source PDF.
#
# Usage:
#   ./split_and_upload.sh
#   ./split_and_upload.sh --from-buffer    # also pull PDFs out of tmp subfolders
#   ./split_and_upload.sh --dry-run

set -euo pipefail

MAX_REPO_GB=7
SOFT_REPO_GB=6
MIN_FREE_GB=2
MAX_PAGE_BYTES=$((90 * 1024 * 1024))
GITHUB_OWNER="HemachandranSS"
BOOKS_PARENT=""
LIST_DIR=""
FROM_BUFFER=0
DRY_RUN=0
BATCH_NUMBER=1

MAX_REPO_BYTES=$((MAX_REPO_GB * 1000 * 1000 * 1000))
SOFT_REPO_BYTES=$((SOFT_REPO_GB * 1000 * 1000 * 1000))
MIN_FREE_BYTES=$((MIN_FREE_GB * 1024 * 1024 * 1024))

usage() {
  cat <<'EOF'
Usage: ./split_and_upload.sh [--from-buffer] [--dry-run]

  --from-buffer  Move PDFs from tmp subdirectories into tmp/ before splitting.
  --dry-run      Show the plan without splitting, committing, or creating repos.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-buffer) FROM_BUFFER=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

SCRIPT_PATH="$(readlink -f "$0")"
REPO_DIR="$(pwd)"
REPO_NAME="$(basename "$REPO_DIR")"

if [[ ! "$REPO_NAME" =~ ^books([0-9]+)$ ]]; then
  echo "Run this script from a booksN directory (for example books32)." >&2
  exit 1
fi

REPO_NUMBER="${BASH_REMATCH[1]}"
BOOKS_PARENT="$(dirname "$REPO_DIR")"
LIST_DIR="${BOOKS_PARENT}/uploaded-books-lists"
mkdir -p "$LIST_DIR" "$REPO_DIR/tmp" "$REPO_DIR/books/visual-books" "$REPO_DIR/uploaded_books"

log() { printf '%s\n' "$*"; }
hr() { log "============================================================"; }

bytes_to_gb() {
  # Match the file manager more closely: 1 GB = 1000^3 bytes.
  awk -v b="$1" 'BEGIN { printf "%.2f", b / 1000 / 1000 / 1000 }'
}

bytes_to_gib() {
  awk -v b="$1" 'BEGIN { printf "%.2f", b / 1024 / 1024 / 1024 }'
}

size_report() {
  local books_bytes git_bytes tmp_bytes total_bytes
  books_bytes="$(dir_bytes "$REPO_DIR/books")"
  git_bytes="$(dir_bytes "$REPO_DIR/.git")"
  tmp_bytes="$(dir_bytes "$REPO_DIR/tmp")"
  total_bytes="$(dir_bytes "$REPO_DIR")"
  log "Size breakdown for ${REPO_NAME}:"
  log "  uploaded books/: $(bytes_to_gb "$books_bytes") GB  <- 7 GB cap uses this"
  log "  git history .git/: $(bytes_to_gb "$git_bytes") GB"
  log "  unsplit tmp/: $(bytes_to_gb "$tmp_bytes") GB"
  log "  whole folder: $(bytes_to_gb "$total_bytes") GB"
}

dir_bytes() {
  local path="$1"
  if [[ -e "$path" ]]; then
    du -sb "$path" | awk '{print $1}'
  else
    echo 0
  fi
}

# The 7 GB cap is the uploaded book content in books/.
# tmp/ is not uploaded, and .git/ is local history, so neither is added to the cap.
repo_used_bytes() {
  dir_bytes "$REPO_DIR/books"
}

github_repo_bytes() {
  local kb
  kb="$(gh api "repos/${GITHUB_OWNER}/${REPO_NAME}" --jq '.size' 2>/dev/null || echo 0)"
  echo $((kb * 1024))
}

free_disk_bytes() {
  df -PB1 "$REPO_DIR" | awk 'NR==2 {print $4}'
}

require_free_disk() {
  local avail
  avail="$(free_disk_bytes)"
  log "Free disk: $(bytes_to_gb "$avail") GB"
  if (( avail < MIN_FREE_BYTES )); then
    echo "ERROR: only $(bytes_to_gb "$avail") GB free. Need at least ${MIN_FREE_GB} GB to split and commit safely." >&2
    exit 1
  fi
}

require_tools() {
  local missing=0
  for cmd in git gh ruby gs du awk find python3; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "Missing required command: $cmd" >&2
      missing=1
    fi
  done
  if ! ruby -e 'require "hexapdf"' >/dev/null 2>&1; then
    echo "Ruby gem hexapdf is required." >&2
    missing=1
  fi
  if ! python3 -c 'import fitz' >/dev/null 2>&1; then
    echo "Python package PyMuPDF (fitz) is required to remove OceanofPDF watermarks." >&2
    missing=1
  fi
  if (( missing )); then
    exit 1
  fi
}

safe_stem() {
  local name="$1"
  name="${name%.pdf}"
  name="${name%.PDF}"
  printf '%s' "$name"
}

rename_ocean_pdf() {
  local pdf_path="$1"
  local dir base new_path
  dir="$(dirname "$pdf_path")"
  base="$(basename "$pdf_path")"
  if [[ "$base" == _OceanofPDF.com_* ]]; then
    new_path="${dir}/${base#_OceanofPDF.com_}"
    if (( DRY_RUN )); then
      log "[dry-run] rename $base -> $(basename "$new_path")" >&2
      printf '%s' "$pdf_path"
      return 0
    fi
    if [[ -e "$new_path" ]]; then
      echo "ERROR: cannot rename $base; $(basename "$new_path") already exists." >&2
      return 1
    fi
    mv "$pdf_path" "$new_path"
    log "Renamed: $base -> $(basename "$new_path")" >&2
    printf '%s' "$new_path"
    return 0
  fi
  printf '%s' "$pdf_path"
}

clean_ocean_pdf() {
  local pdf_path="$1"
  if (( DRY_RUN )); then
    log "[dry-run] remove OceanofPDF.com watermark from $(basename "$pdf_path")"
    return 0
  fi
  python3 - "$pdf_path" <<'PY'
import os
import shutil
import sys
import tempfile

import fitz

pdf_path = sys.argv[1]
doc = fitz.open(pdf_path)
modified = False

for page in doc:
    instances = page.search_for("OceanofPDF.com")
    if instances:
        modified = True
        for inst in instances:
            page.add_redact_annot(inst, fill=(1, 1, 1))
        page.apply_redactions()

if modified:
    with tempfile.NamedTemporaryFile(delete=False, suffix=".pdf") as tmp:
        temp_path = tmp.name
    doc.save(temp_path, deflate=True)
    doc.close()
    shutil.move(temp_path, pdf_path)
    print(f"Cleaned OceanofPDF watermark: {pdf_path}")
else:
    doc.close()
    print(f"No OceanofPDF watermark: {pdf_path}")
PY
}

prepare_ocean_pdf() {
  local pdf_path="$1"
  pdf_path="$(rename_ocean_pdf "$pdf_path")"
  clean_ocean_pdf "$pdf_path" >&2
  printf '%s' "$pdf_path"
}

prepare_tmp_ocean_pdfs() {
  local pdf
  log "Renaming and cleaning OceanofPDF files in tmp/ before splitting."
  while IFS= read -r -d '' pdf; do
    prepare_ocean_pdf "$pdf" >/dev/null
  done < <(find "$REPO_DIR/tmp" -maxdepth 1 -type f \( -iname '*.pdf' \) -print0)
}

list_tmp_pdfs() {
  find "$REPO_DIR/tmp" -maxdepth 1 -type f \( -iname '*.pdf' \) -print0 | sort -z
}

list_pending_pdfs() {
  if (( DRY_RUN )); then
    find "$REPO_DIR/tmp" -type f \( -iname '*.pdf' \) -print0 | sort -z
  else
    list_tmp_pdfs
  fi
}

record_existing_books() {
  local dir stem
  [[ -d "$REPO_DIR/books/visual-books" ]] || return 0
  for dir in "$REPO_DIR/books/visual-books"/*; do
    [[ -d "$dir" ]] || continue
    stem="$(basename "$dir")"
    append_uploaded_book "$stem"
  done
}

count_tmp_pdfs() {
  find "$REPO_DIR/tmp" -maxdepth 1 -type f \( -iname '*.pdf' \) | wc -l
}

count_buffer_pdfs() {
  find "$REPO_DIR/tmp" -mindepth 2 -type f \( -iname '*.pdf' \) | wc -l
}

promote_buffer_pdfs() {
  local moved=0
  local src dest base
  while IFS= read -r -d '' src; do
    base="$(basename "$src")"
    dest="$REPO_DIR/tmp/$base"
    if [[ -e "$dest" ]]; then
      dest="$REPO_DIR/tmp/${base%.pdf}_buffer.pdf"
    fi
    if (( DRY_RUN )); then
      log "[dry-run] mv \"$src\" \"$dest\""
    else
      mv "$src" "$dest"
    fi
    moved=$((moved + 1))
  done < <(find "$REPO_DIR/tmp" -mindepth 2 -type f \( -iname '*.pdf' \) -print0)
  log "Moved ${moved} buffer PDF(s) into tmp/."
}

split_pdf() {
  local pdf_path="$1"
  local output_dir="$2"
  ruby -rhexapdf -rfileutils -e '
    pdf_path, output_dir = ARGV
    FileUtils.mkdir_p(output_dir)
    pdf = HexaPDF::Document.open(pdf_path)
    pdf.pages.each_with_index do |page, index|
      page_number = index + 1
      output_path = File.join(output_dir, "#{page_number}.pdf")
      new_pdf = HexaPDF::Document.new
      new_page = new_pdf.import(page)
      new_pdf.pages.add(new_page)
      new_pdf.write(output_path)
      puts "Created #{page_number}.pdf"
    end
    puts "Done! #{pdf.pages.count} pages created."
  ' "$pdf_path" "$output_dir"
}

compress_pdf() {
  local pdf_path="$1"
  local original_size quality compressed_path compressed_size
  original_size="$(stat -c '%s' "$pdf_path")"
  if (( original_size <= MAX_PAGE_BYTES )); then
    return 0
  fi

  log "Oversized page: $pdf_path ($(awk -v s="$original_size" 'BEGIN { printf "%.2f MB", s/1024/1024 }'))"
  for quality in /prepress /printer /ebook /screen; do
    compressed_path="${pdf_path}.compressed_${quality#/}.pdf"
    rm -f "$compressed_path"
    log "Trying Ghostscript ${quality}"
    if ! gs -sDEVICE=pdfwrite -dCompatibilityLevel=1.4 -dPDFSETTINGS="$quality" \
      -dNOPAUSE -dBATCH -sOutputFile="$compressed_path" "$pdf_path" >/dev/null; then
      rm -f "$compressed_path"
      continue
    fi
    if [[ ! -f "$compressed_path" ]]; then
      continue
    fi
    compressed_size="$(stat -c '%s' "$compressed_path")"
    if (( compressed_size >= original_size )); then
      rm -f "$compressed_path"
      continue
    fi
    if (( compressed_size <= MAX_PAGE_BYTES )); then
      mv -f "$compressed_path" "$pdf_path"
      log "Compressed to $(awk -v s="$compressed_size" 'BEGIN { printf "%.2f MB", s/1024/1024 }')"
      return 0
    fi
    original_size="$compressed_size"
    mv -f "$compressed_path" "$pdf_path"
  done

  original_size="$(stat -c '%s' "$pdf_path")"
  if (( original_size > MAX_PAGE_BYTES )); then
    log "ERROR: could not compress below 90 MB: $pdf_path"
    return 1
  fi
}

compress_book_pages() {
  local output_dir="$1"
  local page
  while IFS= read -r -d '' page; do
    compress_pdf "$page" || return 1
  done < <(find "$output_dir" -type f -iname '*.pdf' -print0)
}

append_uploaded_book() {
  local stem="$1"
  local pages_url="https://${GITHUB_OWNER}.github.io/${REPO_NAME}/books/visual-books/${stem}"
  local viewer_path="${REPO_NAME}/books/visual-books/${stem}"
  local viewer_url="https://${GITHUB_OWNER}.github.io/visual-book/pages/dual_pdf_viewer.html?book=${viewer_path}"
  local json_line

  mkdir -p "$REPO_DIR/uploaded_books" "$LIST_DIR"

  grep -qxF "$stem" "$REPO_DIR/uploaded_books/${REPO_NAME}.txt" 2>/dev/null || printf '%s\n' "$stem" >> "$REPO_DIR/uploaded_books/${REPO_NAME}.txt"
  grep -qxF "$stem" "$LIST_DIR/${REPO_NAME}.txt" 2>/dev/null || printf '%s\n' "$stem" >> "$LIST_DIR/${REPO_NAME}.txt"
  grep -qxF "$viewer_path" "$LIST_DIR/visual_book_paths.txt" 2>/dev/null || printf '%s\n' "$viewer_path" >> "$LIST_DIR/visual_book_paths.txt"
  grep -qxF "$pages_url" "$LIST_DIR/github_pages_urls.txt" 2>/dev/null || printf '%s\n' "$pages_url" >> "$LIST_DIR/github_pages_urls.txt"
  grep -qxF "$REPO_NAME	$stem	$viewer_path	$viewer_url" "$LIST_DIR/uploaded_books.tsv" 2>/dev/null || printf '%s\t%s\t%s\t%s\n' "$REPO_NAME" "$stem" "$viewer_path" "$viewer_url" >> "$LIST_DIR/uploaded_books.tsv"

  json_line="$(python3 - "$REPO_NAME" "$stem" "$viewer_path" "$pages_url" "$viewer_url" <<'PY'
import json, sys
repo, stem, viewer_path, pages_url, viewer_url = sys.argv[1:]
print(json.dumps({
    "repo": repo,
    "folder": stem,
    "visual_book_path": viewer_path,
    "github_pages_url": pages_url,
    "visual_book_viewer": viewer_url,
}, ensure_ascii=False))
PY
)"
  printf '%s\n' "$json_line" >> "$LIST_DIR/uploaded_books.jsonl"
  write_visual_book_snippets
}

write_visual_book_snippets() {
  python3 - "$LIST_DIR" <<'PY'
import json, os, sys
from collections import defaultdict

list_dir = sys.argv[1]
jsonl = os.path.join(list_dir, "uploaded_books.jsonl")
rows = []
if os.path.exists(jsonl):
    with open(jsonl, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if line:
                rows.append(json.loads(line))

by_repo = defaultdict(list)
seen = set()
unique = []
for row in rows:
    key = (row["repo"], row["folder"])
    if key in seen:
        continue
    seen.add(key)
    unique.append(row)
    by_repo[row["repo"]].append(row["folder"])

with open(os.path.join(list_dir, "uploaded_books.json"), "w", encoding="utf-8") as fh:
    json.dump(unique, fh, indent=2, ensure_ascii=False)
    fh.write("\n")

js_path = os.path.join(list_dir, "visual_book_file_lists.js")
with open(js_path, "w", encoding="utf-8") as fh:
    fh.write("// Generated by split_and_upload.sh for visual-book\n")
    for repo in sorted(by_repo, key=lambda name: int(name.replace("books", "") or 0)):
        fh.write(f"const {repo}Files = [\n")
        for folder in by_repo[repo]:
            fh.write(f'  "{folder}.pdf",\n')
        fh.write("];\n\n")
        fh.write(f"const {repo}Books = {repo}Files.map(\n")
        fh.write("  (fileName) =>\n")
        fh.write(f"    `https://hemachandranss.github.io/{repo}/books/visual-books/${{fileName.replace(/\\.pdf$/, \"\")}}`\n")
        fh.write(");\n\n")

cards_path = os.path.join(list_dir, "visual_book_cards.html")
with open(cards_path, "w", encoding="utf-8") as fh:
    fh.write("<!-- Generated by split_and_upload.sh for visual-book -->\n")
    for row in unique:
        title = row["folder"].replace("_", " ")
        fh.write(
            f'<a class="card" href="dual_pdf_viewer.html?book={row["visual_book_path"]}" target="_blank">\n'
            f'    <h2 class="card-title">{title}</h2>\n'
            f"</a>\n"
        )
PY
}

git_commit_push() {
  local message="$1"
  if (( DRY_RUN )); then
    log "[dry-run] git add/commit/push: $message"
    return 0
  fi
  git -C "$REPO_DIR" add books/visual-books/
  if git -C "$REPO_DIR" diff --cached --quiet; then
    log "No staged book changes to commit."
    return 0
  fi
  git -C "$REPO_DIR" commit -m "$message"
  git -C "$REPO_DIR" push origin HEAD:main
}

publish_github_pages() {
  local repo="$1"
  if (( DRY_RUN )); then
    log "[dry-run] publish GitHub Pages from ${repo} main"
    return 0
  fi

  if gh api "repos/${GITHUB_OWNER}/${repo}/pages" >/dev/null 2>&1; then
    gh api --method PUT "repos/${GITHUB_OWNER}/${repo}/pages" \
      -f "source[branch]=main" -f "source[path]=/" >/dev/null || true
    log "GitHub Pages source set to ${repo} main."
  else
    gh api --method POST "repos/${GITHUB_OWNER}/${repo}/pages" \
      -f "source[branch]=main" -f "source[path]=/" >/dev/null
    log "Enabled GitHub Pages for ${repo} from main."
  fi

  if gh api --method POST "repos/${GITHUB_OWNER}/${repo}/pages/builds" >/dev/null 2>&1; then
    log "Requested GitHub Pages build for ${repo}."
  else
    log "GitHub Pages build request skipped or already running for ${repo}."
  fi
  log "Pages URL: https://${GITHUB_OWNER}.github.io/${repo}/"
}

enable_github_pages() {
  publish_github_pages "$1"
}

ensure_origin() {
  if git -C "$REPO_DIR" remote get-url origin >/dev/null 2>&1; then
    return 0
  fi
  git -C "$REPO_DIR" remote add origin "https://github.com/${GITHUB_OWNER}/${REPO_NAME}.git"
}

cleanup_filled_repo() {
  log "Removing splitter and tmp from filled repo ${REPO_NAME}."
  if (( DRY_RUN )); then
    log "[dry-run] git rm split scripts, rm -rf tmp, commit cleanup"
    return 0
  fi
  rm -rf "$REPO_DIR/tmp"
  git -C "$REPO_DIR" rm -f --ignore-unmatch split_pdf_per_page.rb split_and_upload.sh README.md || true
  git -C "$REPO_DIR" add -u
  if [[ -d "$REPO_DIR/uploaded_books" ]]; then
    git -C "$REPO_DIR" add uploaded_books || true
  fi
  if ! git -C "$REPO_DIR" diff --cached --quiet; then
    git -C "$REPO_DIR" commit -m "Move splitter and tmp to next books repo"
    git -C "$REPO_DIR" push origin HEAD:main
  fi
  publish_github_pages "$REPO_NAME"
}

remove_local_filled_repo() {
  local filled_dir="$1"
  local filled_name
  filled_name="$(basename "$filled_dir")"

  if [[ ! "$filled_name" =~ ^books([0-9]+)$ ]]; then
    echo "Refusing to remove unexpected directory: $filled_dir" >&2
    return 1
  fi
  if [[ "$filled_dir" == "$REPO_DIR" ]]; then
    echo "Refusing to remove the active repo: $filled_dir" >&2
    return 1
  fi
  if (( DRY_RUN )); then
    log "[dry-run] remove local filled repo $filled_dir"
    return 0
  fi
  if [[ ! -d "$filled_dir" ]]; then
    log "Local filled repo already removed: $filled_dir"
    return 0
  fi

  if [[ -d "$filled_dir/.git" ]]; then
    git -C "$filled_dir" fetch origin main >/dev/null 2>&1 || true
    if [[ -n "$(git -C "$filled_dir" status --porcelain)" ]]; then
      echo "ERROR: $filled_name has uncommitted changes; local folder was kept." >&2
      return 1
    fi
    if [[ "$(git -C "$filled_dir" rev-parse HEAD)" != "$(git -C "$filled_dir" rev-parse origin/main)" ]]; then
      echo "ERROR: $filled_name is not fully pushed; local folder was kept." >&2
      return 1
    fi
  fi

  log "Removing local filled repo ${filled_dir}"
  log "GitHub repo https://github.com/${GITHUB_OWNER}/${filled_name} stays published."
  rm -rf "$filled_dir"
}

create_next_repo() {
  local next_number=$((REPO_NUMBER + 1))
  local next_name="books${next_number}"
  local next_dir="${BOOKS_PARENT}/${next_name}"
  local remaining_pdf split_dir

  hr
  log "Repo ${REPO_NAME} is at $(bytes_to_gb "$(repo_used_bytes)") GB."
  log "Creating ${next_name} and moving remaining books."
  hr

  if (( DRY_RUN )); then
    log "[dry-run] create ${next_dir}, gh repo create ${GITHUB_OWNER}/${next_name}"
    log "[dry-run] publish ${REPO_NAME} main, then remove local ${REPO_DIR}"
    return 0
  fi

  mkdir -p "$next_dir/tmp" "$next_dir/books/visual-books" "$next_dir/uploaded_books"

  if [[ -d "$REPO_DIR/tmp" ]]; then
    # Remaining source PDFs, including buffer subdirectories.
    find "$REPO_DIR/tmp" -mindepth 1 -maxdepth 1 -exec mv {} "$next_dir/tmp/" \;
  fi

  # Uncommitted split folders must not be added to the filled repo.
  if [[ -d "$REPO_DIR/books/visual-books" ]]; then
    local book_dir book_name
    for book_dir in "$REPO_DIR/books/visual-books"/*; do
      [[ -d "$book_dir" ]] || continue
      book_name="$(basename "$book_dir")"
      if [[ -z "$(git -C "$REPO_DIR" ls-files "books/visual-books/${book_name}")" ]]; then
        log "Moving uncommitted split ${book_name} to ${next_name}"
        mv "$book_dir" "$next_dir/books/visual-books/"
      fi
    done
  fi

  for split_dir in split_pdf_per_page.rb split_and_upload.sh .gitignore README.md; do
    if [[ -e "$REPO_DIR/$split_dir" ]]; then
      mv "$REPO_DIR/$split_dir" "$next_dir/$split_dir"
    fi
  done

  if [[ -d "$REPO_DIR/uploaded_books" ]]; then
    cp -a "$REPO_DIR/uploaded_books/." "$next_dir/uploaded_books/" || true
  fi

  if [[ ! -d "$next_dir/.git" ]]; then
    git -C "$next_dir" init -b main
  fi

  if ! gh repo view "${GITHUB_OWNER}/${next_name}" >/dev/null 2>&1; then
    gh repo create "${GITHUB_OWNER}/${next_name}" --public --description "${next_name} visual books"
  fi

  if ! git -C "$next_dir" remote get-url origin >/dev/null 2>&1; then
    git -C "$next_dir" remote add origin "https://github.com/${GITHUB_OWNER}/${next_name}.git"
  fi

  cat > "$next_dir/README.md" <<EOF
# ${next_name}
EOF

  git -C "$next_dir" add README.md .gitignore split_pdf_per_page.rb split_and_upload.sh uploaded_books 2>/dev/null || true
  if ! git -C "$next_dir" diff --cached --quiet; then
    git -C "$next_dir" commit -m "Start ${next_name}"
  fi
  git -C "$next_dir" push -u origin main
  publish_github_pages "$next_name"

  cleanup_filled_repo

  local filled_dir="$REPO_DIR"
  REPO_DIR="$next_dir"
  REPO_NAME="$next_name"
  REPO_NUMBER="$next_number"
  cd "$REPO_DIR"
  log "Switched to ${REPO_DIR}"
  remove_local_filled_repo "$filled_dir"
}

maybe_rollover_before_book() {
  local used
  used="$(repo_used_bytes)"
  size_report
  log "Current ${REPO_NAME} uploaded books size: $(bytes_to_gb "$used") GB (soft ${SOFT_REPO_GB} GB, cap ${MAX_REPO_GB} GB)"
  if (( used >= MAX_REPO_BYTES )); then
    create_next_repo
    return 0
  fi
  if (( used >= SOFT_REPO_BYTES )); then
    log "${REPO_NAME} has passed ${SOFT_REPO_GB} GB; continuing until ${MAX_REPO_GB} GB."
  fi
}

count_other_books() {
  local stem="$1"
  find "$REPO_DIR/books/visual-books" -mindepth 1 -maxdepth 1 -type d ! -name "$stem" | wc -l | tr -d '[:space:]'
}

move_book_to_next_repo() {
  local output_dir="$1"
  local pdf_path="$2"
  local next_number=$((REPO_NUMBER + 1))
  local next_name="books${next_number}"
  local next_dir="${BOOKS_PARENT}/${next_name}"

  mkdir -p "$next_dir/books/visual-books" "$next_dir/tmp"
  mv "$output_dir" "$next_dir/books/visual-books/"
  if [[ -f "$pdf_path" ]]; then
    mv "$pdf_path" "$next_dir/tmp/"
  fi
  create_next_repo
}

rollover_if_book_does_not_fit() {
  local output_dir="$1"
  local pdf_path="$2"
  local stem used book_bytes other_books
  stem="$(basename "$output_dir")"
  used="$(repo_used_bytes)"
  book_bytes="$(dir_bytes "$output_dir")"
  other_books="$(count_other_books "$stem")"

  log "Split size for ${stem}: $(bytes_to_gb "$book_bytes") GB"
  log "Other books already in ${REPO_NAME}: ${other_books}"

  # One book larger than 7 GB still needs a home. Keep it if this repo has no
  # other books; otherwise move that single book to the next repo.
  if (( book_bytes >= MAX_REPO_BYTES )); then
    if (( other_books == 0 )); then
      log "Single book ${stem} is $(bytes_to_gb "$book_bytes") GB. Keeping it as the only book in ${REPO_NAME}."
      return 1
    fi
    log "Single book ${stem} exceeds ${MAX_REPO_GB} GB. Moving it to the next repo."
    if (( DRY_RUN )); then
      return 0
    fi
    move_book_to_next_repo "$output_dir" "$pdf_path"
    return 0
  fi

  if (( used < MAX_REPO_BYTES )); then
    return 1
  fi

  if (( other_books == 0 )); then
    log "Repo ${REPO_NAME} has only ${stem}; keeping this single book even though size is $(bytes_to_gb "$used") GB."
    return 1
  fi

  log "Adding this book would put ${REPO_NAME} at $(bytes_to_gb "$used") GB, over the ${MAX_REPO_GB} GB cap."
  if (( DRY_RUN )); then
    return 0
  fi

  move_book_to_next_repo "$output_dir" "$pdf_path"
  return 0
}

process_one_pdf() {
  local pdf_path="$1"
  local stem output_dir
  stem="$(safe_stem "$(basename "$pdf_path")")"
  output_dir="$REPO_DIR/books/visual-books/${stem}"

  hr
  log "PROCESSING: $(basename "$pdf_path")"
  log "Repo: ${REPO_NAME}"
  hr

  require_free_disk
  maybe_rollover_before_book
  pdf_path="$REPO_DIR/tmp/$(basename "$pdf_path")"
  if [[ -f "$pdf_path" ]]; then
    pdf_path="$(prepare_ocean_pdf "$pdf_path")"
  fi
  stem="$(safe_stem "$(basename "$pdf_path")")"
  output_dir="$REPO_DIR/books/visual-books/${stem}"

  if [[ -d "$output_dir" ]] && [[ -n "$(find "$output_dir" -mindepth 1 -print -quit 2>/dev/null)" ]]; then
    log "Already processed: $stem"
    if (( ! DRY_RUN )); then
      if [[ -z "$(git -C "$REPO_DIR" ls-files "books/visual-books/${stem}")" ]]; then
        log "Committing previously split book ${stem}"
        git_commit_push "Add ${stem}"
      fi
      if [[ -f "$pdf_path" ]]; then
        rm -f "$pdf_path"
      fi
    fi
    append_uploaded_book "$stem"
    return 0
  fi

  if (( DRY_RUN )); then
    log "[dry-run] split $pdf_path -> $output_dir, compress, commit, push"
    return 0
  fi

  split_pdf "$pdf_path" "$output_dir"
  compress_book_pages "$output_dir"

  if rollover_if_book_does_not_fit "$output_dir" "$pdf_path"; then
    output_dir="$REPO_DIR/books/visual-books/${stem}"
    pdf_path="$REPO_DIR/tmp/$(basename "$pdf_path")"
    git_commit_push "Add ${stem}"
    append_uploaded_book "$stem"
    rm -f "$pdf_path"
    BATCH_NUMBER=$((BATCH_NUMBER + 1))
    return 0
  fi

  git_commit_push "Add ${stem}"
  append_uploaded_book "$stem"
  rm -f "$pdf_path"
  log "Uploaded ${stem} to ${REPO_NAME}"
  log "GitHub repo size now: $(bytes_to_gb "$(github_repo_bytes)") GB"
  BATCH_NUMBER=$((BATCH_NUMBER + 1))
}

main() {
  require_tools
  cd "$REPO_DIR"
  ensure_origin

  hr
  log "Split and upload from ${REPO_DIR}"
  log "Place PDFs in tmp/ . Subdirectories are buffer only."
  hr

  record_existing_books

  local tmp_count buffer_count
  tmp_count="$(count_tmp_pdfs | tr -d '[:space:]')"
  buffer_count="$(count_buffer_pdfs | tr -d '[:space:]')"
  log "PDFs in tmp/: ${tmp_count}"
  log "PDFs in tmp buffer subdirectories: ${buffer_count}"

  if (( FROM_BUFFER )) || { (( tmp_count == 0 )) && (( buffer_count > 0 )); }; then
    log "Promoting buffer PDFs into tmp/."
    promote_buffer_pdfs
  fi

  prepare_tmp_ocean_pdfs

  if (( DRY_RUN )); then
    maybe_rollover_before_book
    while IFS= read -r -d '' pdf; do
      process_one_pdf "$pdf"
    done < <(list_pending_pdfs)
    write_visual_book_snippets
    log "Dry run complete."
    return 0
  fi

  local processed=0
  while IFS= read -r -d '' pdf; do
    process_one_pdf "$pdf"
    processed=$((processed + 1))
  done < <(list_tmp_pdfs)

  # If more PDFs remain in the buffer, keep going until tmp and buffer are empty
  # or the user only wanted the current tmp/ drop.
  if (( FROM_BUFFER )); then
    while (( "$(count_buffer_pdfs)" > 0 )); do
      promote_buffer_pdfs
      prepare_tmp_ocean_pdfs
      while IFS= read -r -d '' pdf; do
        process_one_pdf "$pdf"
        processed=$((processed + 1))
      done < <(list_tmp_pdfs)
    done
  fi

  write_visual_book_snippets
  publish_github_pages "$REPO_NAME"
  hr
  log "ALL PROCESSING COMPLETED"
  log "Processed books this run: ${processed}"
  log "Current repo: ${REPO_NAME} ($(bytes_to_gb "$(repo_used_bytes)") GB)"
  log "Uploaded book list for visual-book:"
  log "  ${LIST_DIR}/uploaded_books.json"
  log "  ${LIST_DIR}/visual_book_file_lists.js"
  log "  ${LIST_DIR}/visual_book_cards.html"
  log "  ${LIST_DIR}/visual_book_paths.txt"
  hr
}

main

# Plan: Updating the GS Databases

**Goal:** Expand each species database in `socru/data/` to capture novel GS types present in complete genomes deposited on NCBI since the original publication (2020), using a reproducible, automatable pipeline.

---

## Background

Each species database lives in `socru/data/<Species_name>/` and contains:

```
1.fa.gz  2.fa.gz  ...  N.fa.gz   ← reference fragment sequences
profile.txt                        ← tab-delimited GS type registry
profile.txt.yml                    ← metadata: dnaA fragment, dif fragment, reference genome path
```

`profile.txt.yml` records the original reference genome path (e.g. `Escherichia/coli/K-12_substr._MG1655/GCF_000005845.2_ASM584v2_genomic.fna.gz`). The NCBI accession embedded there is the anchor for fetching new genomes.

The existing tooling already supports incremental updates:

| Script | Purpose |
|---|---|
| `socru_create` | Build a new database from a single reference genome |
| `socru` | Assign a GS type to a genome (outputs YELLOW for novel types) |
| `socru_update_profile` | Append novel profiles from a `socru` output file to `profile.txt` |
| `socru_rebuild_profile` | Compact a profile (renumber GS0.x → GS{N}.x, YELLOW → GREEN) |
| `socru_shrink_database` | Reduce fragment FASTA size to conserved regions only |

---

## Phase 1 — Audit (1–2 days)

**Goal:** Establish a baseline of what is already in each database and how many new assemblies exist on NCBI.

### 1.1 Extract current reference accessions

Parse `profile.txt.yml` for every species to extract `reference_genome`. The GCF accession is embedded in the path. Build a table:

```
Species | Current_GCF | Fragment_count | GS_types_in_profile
```

```bash
python3 - <<'EOF'
import os, yaml, re

data_dir = "socru/data"
for species in sorted(os.listdir(data_dir)):
    yml = os.path.join(data_dir, species, "profile.txt.yml")
    if not os.path.exists(yml):
        continue
    with open(yml) as fh:
        meta = yaml.safe_load(fh)
    ref = meta.get("reference_genome", "")
    m = re.search(r"(GCF_\d+\.\d+)", ref)
    acc = m.group(1) if m else "unknown"
    print(f"{species}\t{acc}")
EOF
```

### 1.2 Query NCBI for new complete genomes per species

Use the NCBI `datasets` CLI to count complete assemblies available today vs. what is already represented. Prioritise species where the gap is large or where the species is of high clinical / research interest.

```bash
# Install datasets CLI if not present:
# conda install -c conda-forge ncbi-datasets-cli

# Example: count complete Escherichia coli assemblies
datasets summary genome taxon "Escherichia coli" \
    --assembly-level complete \
    --as-json-lines \
  | jq -r '.accession' \
  | wc -l
```

Output: a ranked table of species × new-assembly-count. Use this to decide update priority.

---

## Phase 2 — Environment Setup (half day)

Ensure all tools are available and pinned to reproducible versions:

```bash
conda create -n socru-update -c conda-forge -c bioconda \
    python>=3.8 \
    socru \
    ncbi-datasets-cli \
    barrnap \
    blast \
    pigz

conda activate socru-update
```

Record exact versions in an `environment.yml` file and commit it to the repository alongside the updated databases.

---

## Phase 3 — Per-species Update Pipeline

For each species to be updated, run the following steps. The commands below are written for a single species (`$SPECIES`) and can be wrapped in a loop or submitted as array jobs on an HPC.

### 3.1 Download new complete genomes

```bash
SPECIES="Escherichia_coli"
TAXON="Escherichia coli"    # NCBI taxon name (may differ from directory name)
OUTDIR="update_work/${SPECIES}"
mkdir -p "${OUTDIR}/assemblies"

datasets download genome taxon "${TAXON}" \
    --assembly-level complete \
    --include genome \
    --filename "${OUTDIR}/assemblies.zip"

unzip -q "${OUTDIR}/assemblies.zip" -d "${OUTDIR}/assemblies"
```

### 3.2 Deduplicate against existing reference

The accession recorded in `profile.txt.yml` is the original reference. Skip that assembly to avoid re-processing it.

```bash
CURRENT_GCF=$(python3 -c "
import yaml
with open('socru/data/${SPECIES}/profile.txt.yml') as f:
    m = yaml.safe_load(f)
import re
print(re.search(r'GCF_\d+\.\d+', m.get('reference_genome','')).group())
")

find "${OUTDIR}/assemblies" -name "*.fna" \
  | grep -v "${CURRENT_GCF}" \
  > "${OUTDIR}/new_assemblies.txt"

echo "New assemblies to process: $(wc -l < ${OUTDIR}/new_assemblies.txt)"
```

### 3.3 Run socru on every new assembly

```bash
THREADS=4
RESULTS_DIR="${OUTDIR}/socru_results"
mkdir -p "${RESULTS_DIR}"

while read FASTA; do
    SAMPLE=$(basename "${FASTA}" .fna)
    socru \
        --output_file "${RESULTS_DIR}/${SAMPLE}.txt" \
        --threads "${THREADS}" \
        "${SPECIES}" "${FASTA}"
done < "${OUTDIR}/new_assemblies.txt"
```

YELLOW lines in output indicate novel GS types not yet in the profile.

### 3.4 Collect novel profiles

```bash
# Concatenate all YELLOW (novel valid) results into a single update file
grep "YELLOW" "${RESULTS_DIR}"/*.txt \
  | awk -F'\t' '{print $1"\t"$2"\t"$3}' \
  > "${OUTDIR}/novel_profiles.txt"

echo "Novel GS types found: $(wc -l < ${OUTDIR}/novel_profiles.txt)"
```

If `novel_profiles.txt` is empty, the existing database already covers all newly available genomes. No further action needed for this species.

### 3.5 Update the profile

```bash
# Back up original
cp "socru/data/${SPECIES}/profile.txt" \
   "socru/data/${SPECIES}/profile.txt.bak"

socru_update_profile \
    "${OUTDIR}/novel_profiles.txt" \
    "socru/data/${SPECIES}/profile.txt" \
    --output_file "socru/data/${SPECIES}/profile.txt.new"

mv "socru/data/${SPECIES}/profile.txt.new" \
   "socru/data/${SPECIES}/profile.txt"
```

### 3.6 Rebuild the profile (renumber GS0.x entries)

After adding novel types, GS0.x entries may be eligible for promotion to named GS types:

```bash
socru_rebuild_profile \
    "socru/data/${SPECIES}/profile.txt" \
    --output_file "socru/data/${SPECIES}/profile.txt.rebuilt"

mv "socru/data/${SPECIES}/profile.txt.rebuilt" \
   "socru/data/${SPECIES}/profile.txt"
```

### 3.7 Optionally shrink fragment FASTAs

If the fragment files have grown or new reference FASTAs were added, re-run the shrink step to keep the repository lightweight:

```bash
socru_shrink_database \
    "socru/data/${SPECIES}" \
    "${OUTDIR}/shrunk_db" \
    # (blast results from step 3.3 can be reused here)

# Replace original with shrunk version
rsync -a "${OUTDIR}/shrunk_db/" "socru/data/${SPECIES}/"
```

---

## Phase 4 — New Species

If users have requested species not currently in the database, or if the Phase 1 audit reveals species with zero coverage, create databases from scratch:

```bash
NEW_SPECIES="Klebsiella_aerogenes"
REFERENCE_FASTA="reference.fna.gz"

socru_create \
    "socru/data/${NEW_SPECIES}" \
    "${REFERENCE_FASTA}" \
    --threads 4

# Then run Phase 3 steps 3.1–3.6 to populate with all known assemblies
```

---

## Phase 5 — Validation (1–2 days)

### 5.1 Self-consistency check

Re-run `socru` on the original reference genome for each updated species. It must return `GS1.0` (or whatever the founding GS type is) and `GREEN`:

```bash
for SPECIES in socru/data/*/; do
    SPECIES=$(basename "${SPECIES}")
    YML="socru/data/${SPECIES}/profile.txt.yml"
    [ -f "${YML}" ] || continue
    REF=$(python3 -c "
import yaml, re
with open('${YML}') as f: m = yaml.safe_load(f)
print(re.search(r'GCF_\d+\.\d+', m.get('reference_genome','')).group())
")
    # Download and re-type the reference; expect GREEN output
    # (wrap in your preferred job scheduler)
done
```

### 5.2 Regression: no previously known type should change

Compare old and new `profile.txt` for each species. Every GS type present in the original file must still be present and have the same fragment pattern:

```bash
diff <(sort "socru/data/${SPECIES}/profile.txt.bak") \
     <(sort "socru/data/${SPECIES}/profile.txt") \
  | grep "^<"   # lines only in original — should be empty
```

### 5.3 Novel-type spot check

For a random sample of YELLOW-promoted entries, manually inspect the raw `socru` output (fragment order, BLAST hits, operon directions) to confirm the assignment is biologically plausible.

---

## Phase 6 — Database Versioning

### 6.1 Add a `db_version` field to `profile.txt.yml`

Update `ProfileGenerator.py` to write a `db_version` timestamp when creating or updating a database:

```yaml
db_version: "2025-01"
reference_genome: Escherichia/coli/...
dnaa_fragment: 3
dnaa_forward_orientation: false
dif_fragment: 1
```

This lets users and publications cite the exact database version used, independent of the Socru software version.

### 6.2 Tag a database release

After all species are updated and validated:

```bash
git tag -a db-2025-01 -m "GS database update January 2025"
git push origin db-2025-01
```

Publish the updated `socru/data/` directory as a GitHub Release asset (or Zenodo deposit) so users can download just the databases without cloning the full repository.

---

## Effort Estimate

| Phase | Work | Estimated effort |
|---|---|---|
| 1 — Audit | Script to extract accessions, NCBI query per species | 1–2 days |
| 2 — Environment | Conda env, version pinning | 0.5 days |
| 3 — Update pipeline | Shell/Python wrapper, HPC submission | 2–3 days |
| 4 — New species | Per species: ~1 h each, depending on assembly count | Variable |
| 5 — Validation | Self-consistency and regression scripts | 1–2 days |
| 6 — Versioning | Code change to ProfileGenerator, tagging | 0.5 days |
| **Total** | | **~6–9 days (excluding new species)** |

Most of the runtime is compute (barrnap + BLAST per assembly). For species with hundreds of complete assemblies this is best submitted to an HPC cluster as an array job.

---

## Prerequisites

- `ncbi-datasets-cli` installed and authenticated (no API key needed for moderate usage; key recommended for bulk downloads)
- `barrnap` and `blastn` on PATH
- Sufficient disk space (~500 MB–2 GB for downloads per high-density species such as *E. coli* or *K. pneumoniae*)
- Access to an HPC cluster or cloud compute for the larger species (optional but recommended)

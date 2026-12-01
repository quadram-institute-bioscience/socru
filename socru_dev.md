# socru — Developer Documentation

## Overview

*socru* is a Python 3 tool that assigns a **Genome Structure (GS) type** to a complete bacterial genome assembly. The GS type encodes the *order* and *orientation* of chromosomal fragments that lie between ribosomal RNA (rRNA) operons, relative to a species-specific reference baseline. The method is described in full in:

> Page, Ainsworth & Langridge (2020). *Microbial Genomics* 6. DOI: 10.1099/mgen.0.000396

The GS identifier takes the form `GSX.Y`:

- **X** — order number: which permutation of fragment order this arrangement represents (relative to the baseline).
- **Y** — orientation number: a binary integer encoding which fragments are inverted relative to the baseline. Bit position = fragment number − 1 (LSB = fragment 1). E.g., `GS1.6` means order 1 with fragments 2 and 3 both inverted (binary `110` → decimal `6`).

---

## Repository Layout

```
socru/
├── scripts/              # CLI entry-point scripts (installed to PATH)
│   ├── socru             # Main analysis command
│   ├── socru_create      # Create a new species database
│   ├── socru_update_profile
│   ├── socru_rebuild_profile
│   ├── socru_shrink_database
│   └── socru_species
├── socru/                # Python package
│   ├── __init__.py       # Package version
│   ├── data/             # Bundled species databases
│   │   ├── dnaA.fa.gz    # Reference dnaA sequences
│   │   ├── dif.fa.gz     # Reference dif sequences
│   │   └── <species>/    # One directory per species
│   │       ├── 1.fa[.gz] # Fragment 1 reference sequence
│   │       ├── 2.fa[.gz] # Fragment 2 reference sequence
│   │       ├── ...
│   │       ├── profile.txt      # Known GS types (TSV)
│   │       └── profile.txt.yml  # Metadata (dnaA/dif fragment numbers)
│   ├── Socru.py           # Main analysis pipeline orchestrator
│   ├── SocruCreate.py     # Database creation orchestrator
│   ├── SocruUpdateProfile.py
│   ├── SocruRebuildProfile.py
│   ├── SocruShrinkDatabase.py
│   ├── Barrnap.py         # rRNA operon detection (wraps barrnap)
│   ├── Fasta.py           # FASTA reading & fragment coordinate calculation
│   ├── Fragment.py        # Fragment data structure
│   ├── FragmentFiles.py   # Write fragment sequences to FASTA files
│   ├── Operon.py          # Operon data structure
│   ├── Database.py        # Build a BLAST database from fragment FASTAs
│   ├── Blast.py           # Run blastn
│   ├── BlastResult.py     # BLAST hit data structure
│   ├── FilterBlast.py     # Filter/rank BLAST results; coverage pileups
│   ├── DnaA.py            # Locate origin-of-replication fragment (dnaA)
│   ├── Dif.py             # Locate terminus-of-replication fragment (dif)
│   ├── GATProfile.py      # Fragment order+orientation representation
│   ├── Profiles.py        # Load species database (profile.txt + YAML)
│   ├── ProfileGenerator.py # Generate a new profile.txt for socru_create
│   ├── TypeGenerator.py   # Assign the GS type string
│   ├── ValidateFragments.py # Validate operon directionality
│   ├── PlotProfile.py     # Generate PDF donut-chart visualisation
│   ├── Schemas.py         # List available species databases
│   ├── ShrinkDatabase.py  # Reduce database fragment size by coverage
│   └── Results.py         # Parse/filter socru output files
```

---

## Algorithm — Step by Step

The pipeline is driven by `Socru.run()` → `Socru.run_analysis()`. For every input FASTA file:

### Step 1 — rRNA Operon Detection (`Barrnap.py`)

**Goal:** Find the chromosomal boundaries of every ribosomal operon.

1. Run the external tool **barrnap** on the input FASTA to produce a GFF3 file listing individual rRNA genes (16S, 23S, 5S).
2. `parse_barrnap_output()` parses the GFF3: extracts `(start, end, rRNA_type, strand)` for each gene.
3. `find_boundaries()` uses specific gene pairs to demarcate whole operons:
   - **Forward operon**: starts at the 5′ end of 16S (forward strand) or 5S/23S (reverse strand); ends at the 3′ end of 5S/23S (forward) or 16S (reverse).
   - This logic means the start/end positions define the *outer edges* of the 70S ribosomal unit.
4. Close-together coordinates (within `overlap_margin` = 1500 bp) are collapsed so each operon is counted once.
5. Operons that span the chromosomal start/end point (circular wrap-around) are handled separately by checking whether `(chromosome_length − start) + end < len_70s`.
6. Each detected operon is stored as an `Operon(start, end, direction)` object. `direction=True` means the operon runs left-to-right (forward).

### Step 2 — Fragment Coordinate Calculation (`Fasta.py`)

**Goal:** Define the sequence intervals between operons.

`Fasta.get_chromosome_from_fasta()` reads the largest contig from the FASTA (multi-contig files are handled by picking the longest sequence).

`calc_fragment_coords(boundaries)` turns the list of operon boundaries into a list of **Fragment** coordinate sets:

- For a **circular** chromosome with *n* operons there are *n* fragments. Fragment numbering is done later; here only raw coordinate intervals are produced.
- The "wrap-around" fragment (spanning the chromosomal origin, i.e., the region between the last operon end and the first operon start, going around position 0) is represented as a fragment with two coordinate pairs: `[[last_operon_end, genome_length], [0, first_operon_start]]`.
- All other fragments are single-interval: `[[operon_i_end, operon_i+1_start]]`.
- Each `Fragment` stores the direction of the flanking operons (`operon_forward_start`, `operon_forward_end`) — these are used later for validation.

`populate_fragments_from_chromosome()` concatenates the sequence over all coordinate ranges for each fragment. If `--max_bases_from_ends` is set, very long fragments are trimmed to `N` bases from each end joined with `NNN`, reducing BLAST search time without loss of discriminating power.

### Step 3 — Fragment Ordering and FASTA File Creation (`FragmentFiles.py`)

**Goal:** Number the fragments (largest = 1) and write each to its own temporary FASTA file.

`fragments_with_largest_first()` reorders the fragment list so the longest fragment is first, then assigns sequential numbers 1, 2, 3, … This follows the paper's convention that fragment 1 is the longest. During `socru_create` a custom `--fragment_order` (e.g., `1-2'-3-4`) can override numbering and also reverse-complement specific fragments.

`create_fragment_fastas()` writes each fragment to a file named `<number>.fa` in a temporary directory.

### Step 4 — BLAST Database Construction (`Database.py`)

**Goal:** Build a searchable BLAST database from the species reference fragment FASTAs.

`Database.__init__()`:
1. Reads all `*.fa` and `*.fa.gz` files in the species database directory.
2. Concatenates them into a single temporary FASTA.
3. Runs `makeblastdb -dbtype nucl` to produce a BLAST nucleotide database.

The database directory, subject sequence IDs, and filenames follow the same numbering convention (1.fa = fragment 1, etc.), so the **subject** field in BLAST output directly gives the fragment number.

### Step 5 — BLAST Search and Fragment Identification (`Blast.py`, `FilterBlast.py`, `BlastResult.py`)

**Goal:** Identify which reference fragment each query fragment matches, and in which orientation.

For each query fragment FASTA file produced in Step 3:

1. `Blast.run_blast()` runs:
   ```
   blastn -outfmt 6 -evalue 0.000001 -task megablast -word_size 28 \
          -db <species_db> -query <fragment.fa> | sort -k12 -g -r > results
   ```
   Results are sorted by bit score descending (column 12).

2. `FilterBlast.filter_results()` keeps only hits with `bit_score > min_bit_score` (default 100) AND `alignment_length > min_alignment_length` (default 100).

3. `FilterBlast.return_top_result()` takes the first (highest-scoring) hit.

4. `BlastResult.is_forward()` determines orientation from the hit coordinates:
   - `subject_start < subject_end` → forward
   - `subject_start > subject_end` → reverse complement

5. The result:
   - `top_result.subject` gives the reference **fragment number** (e.g., `"3"`).
   - Orientation: if forward, append `"3"` to the profile; if reverse, append `"3'"`.
   - If no hit passes filters, append `"?"` (unclassified fragment) and save the sequence to `novel_fragments.fa`.

### Step 6 — Orientation Normalisation (`GATProfile.py`)

**Goal:** Ensure the pattern always starts with the fragment containing *dnaA* in the forward direction (as required by the paper's normalisation convention).

`GATProfile.orientate_for_dnaA()` checks whether the fragment whose number equals `dnaA_fragment_number` appears in the list without a prime (`'`) suffix.

- If it appears **with** a prime (i.e., the genome is in the mirror orientation), `invert_fragments()` is called:
  1. All fragment orientations are flipped (primed ↔ unprimed).
  2. The list is reversed.
  3. The list is rotated to start with fragment 1 (or `1'`).

This step resolves the mirroring ambiguity described in the paper (Fig. 1b): two assemblies that are literal mirrors of each other are mapped to the same GS type.

`reorientate_list_to_start_with_one()` performs the rotation: finds the index of `"1"` or `"1'"` and rotates the list so it is first.

### Step 7 — Fragment Validation (`ValidateFragments.py`)

**Goal:** Check that ribosomal operons run from origin to terminus, as required for a biologically valid chromosome.

`ValidateFragments.validate()`:
1. Reorders the fragment objects so the one marked `dna_A=True` is at index 0.
2. Finds the index of the terminus fragment (`dif=True`).
3. **Forward walk** (from origin toward terminus, clockwise): every fragment's `operon_forward_start` must be `True` (operon points →).
4. **Reverse walk** (from the last fragment back to terminus, counterclockwise): every fragment's `operon_forward_start` must be `False` (operon points ←).

If either walk finds a violation, the structure is **invalid** (RED flag). This catches misassemblies as described in the paper (Fig. 1e).

The `Fragment.operon_forward_start` / `operon_forward_end` flags were set in Step 2 from the barrnap-detected operon directions.

### Step 8 — GS Type Assignment (`TypeGenerator.py`, `GATProfile.py`)

**Goal:** Assign the canonical `GSX.Y` string.

**Orientation number (Y)** — `GATProfile.orientation_binary()`:
For each fragment in the normalised list, if it carries a prime suffix (`'`) it contributes `1 << (fragment_number − 1)` to a running total. The total is the binary integer Y. Example: fragments `[1, 3', 2, 4']` → bits set for fragments 3 and 4 → `0b1100` = 12 → Y = 12.

**Order number (X)** — `TypeGenerator.calculate_orientationless_order()`:
1. Strip orientation from all fragments to get just the ordered sequence of numbers (e.g., `[1, 3, 2, 4]`).
2. Search the loaded database profiles for a profile whose stripped version matches.
3. If not found, try the inverted orientation (handles mirror cases).
4. The matching database profile's `.order()` value (the X part of its `GSX.Y` label) becomes the order for this query.
5. If no match is found, X = 0 (novel order).

**Database lookup** — `TypeGenerator.calculate_type()`:
After determining X, iterate again over all database profiles to find an exact full match (including orientation). If found:
- `has_previously_seen = True`
- Quality → `GREEN` (if also structurally valid)

If not found:
- Quality stays `AMBER` (valid but novel) or `RED` (invalid structure).
- GS type string is formed as `GSX.Y` with the computed Y.

**Quality flags:**
| Flag | Meaning |
|------|---------|
| `GREEN` | Known, valid structure — exact match in the database |
| `AMBER` | Valid novel structure — passes biological rules but not in database |
| `RED` | Invalid structure or `GS0` — likely misassembly or unclassifiable |

### Step 9 — Output

`Socru.output_results()` writes a tab-delimited line per input file:
```
<filename>  <quality>  <GS_type>  <frag1>  <frag2>  ...
```

Additional optional outputs:
- `operon_directions.txt` — per-fragment operon arrow directions (Valid/Invalid + `-->` or `<--` per fragment).
- `profile.txt.novel` — new profiles worth adding to the database.
- `novel_fragments.fa` — fragment sequences with no database match.
- `genome_structure.pdf` — donut chart (for GREEN calls only).
- `top_blast_hits` — raw top BLAST result per fragment.

---

## Data Structures

### `Operon` (`Operon.py`)
Simple container:
```python
Operon(start: int, end: int, direction: bool)
```
`direction=True` → operon is on the forward (plus) strand.

### `Fragment` (`Fragment.py`)
```python
Fragment(coords, sequence, number, reversed_frag, dna_A,
         operon_forward_start, operon_forward_end, dif)
```
- `coords` — list of `[start, end]` pairs (one pair per coordinate range, two for the wrap-around fragment).
- `sequence` — `Bio.Seq` object, concatenation of all coordinate ranges.
- `number` — assigned integer label (1 = largest fragment).
- `reversed_frag` — True if BLAST matched in reverse complement orientation.
- `dna_A` / `dif` — True if this fragment hosts the origin/terminus marker.
- `operon_forward_start` / `operon_forward_end` — direction of the flanking operons.

`operon_direction_str()` produces human-readable strings like `--> 2(Ori)` or `<-- 3'`.

### `GATProfile` (`GATProfile.py`)
Central profile representation:
```python
GATProfile(verbose, gat_number=0, fragments=[], orientation_number=0,
           dnaA_fragment_number=3, dif_fragment_number=1)
```
- `fragments` — list of strings like `["1", "3'", "2", "4"]`.
- `gat_number` — the full `"X.Y"` string once assigned (or 0 before lookup).
- `invert_fragments()` — flip all orientations, reverse list, rotate to start with 1.
- `orientate_for_dnaA()` — calls `invert_fragments()` if dnaA fragment appears inverted.
- `orientation_binary()` — compute the integer Y from the primed fragments.
- `does_the_profile_match(other)` — exact string comparison of `fragment_str()`.

### `BlastResult` (`BlastResult.py`)
Wraps one line of BLAST `-outfmt 6` tabular output. Key method:
- `is_forward()` — returns True when `subject_start < subject_end`.

---

## Database Format

Each species database lives in `socru/data/<Species_name>/`:

| File | Description |
|------|-------------|
| `1.fa[.gz]` … `N.fa[.gz]` | Reference sequences for each fragment |
| `profile.txt` | TSV: first column = GS type (`1.0`, `2.3`, …), remaining columns = ordered fragment labels |
| `profile.txt.yml` | YAML metadata |

**`profile.txt` example** (4-fragment genome):
```
GS	Frag_1	Frag_2	Frag_3	Frag_4
1.0	1	2	3	4
1.1	1	2	3	4'
2.0	1	3	2	4
```

**`profile.txt.yml` example:**
```yaml
dnaa_fragment: 3
dnaa_forward_orientation: true
dif_fragment: 1
reference_genome: /path/to/reference.fasta
```

The YAML is read by `Profiles.read_metadata()` to know which fragment number hosts dnaA (for normalisation) and dif (for validation).

---

## Database Creation (`SocruCreate.py`, `ProfileGenerator.py`)

`socru_create` bootstraps a new species database from a single complete reference genome:

1. Run barrnap → detect operon boundaries.
2. Extract and write fragment FASTAs (numbered largest-first, or via `--fragment_order`).
3. Run `DnaA.find_dnaa()`: BLAST the bundled `dnaA.fa.gz` against the fragment FASTAs; the subject of the top hit is the dnaA fragment number.
4. Run `Dif.find_dif()`: same approach with `dif.fa.gz`. Lower thresholds are used (bit_score > 30, alignment_length > 25) because the *dif* site is short (~28 bp).
5. Write `profile.txt` with a single baseline entry (`GS1.0`) listing fragments 1, 2, 3, … in order.
6. Write `profile.txt.yml` with the dnaA/dif fragment numbers and the reference genome path.

**DnaA and Dif detection (`DnaA.py`, `Dif.py`):** Both follow the same pattern — build a BLAST database from the output fragment FASTAs, BLAST the reference marker sequence against it, pick the top hit. `DnaA` uses `blastn` task with `word_size=11` for the more sensitive search needed; `Dif` uses the same but with lower thresholds because *dif* is only ~28 bp.

---

## Database Shrinking (`ShrinkDatabase.py`)

Large fragment FASTAs can be replaced with conserved-region subsets to reduce disk/memory usage (the paper reports ~80% size reduction).

`ShrinkDatabase.shrink_files()`:
1. For each fragment FASTA in the input database, read the sequence.
2. If the sequence is shorter than `target_bases`, copy it unchanged.
3. Otherwise, compute a coverage pileup of BLAST hits against that fragment (`FilterBlast.pileup_fragment()`), find the minimum coverage threshold such that at least `target_bases` positions are covered at that depth (`calc_coverage_threshold()`), then extract those high-coverage coordinate blocks as the representative sequence.
4. Write the trimmed sequences to the output database and gzip them.

The pileup approach ensures only regions that are conserved across multiple genomes (and thus useful for fragment identification) are kept.

---

## Profile Update / Rebuild

- **`SocruUpdateProfile`** — appends a new valid GS profile line to `profile.txt` for a novel arrangement discovered during analysis.
- **`SocruRebuildProfile`** — re-assigns all order numbers sequentially to keep the database tidy after many additions (avoids gaps in numbering).

---

## Visualisation (`PlotProfile.py`)

`PlotProfile.create_plot()` uses matplotlib to draw a donut chart (pie chart with a white central circle):
- Each wedge represents one fragment, sized proportionally to sequence length.
- Fragment labels include the number and "(Ori)" for the dnaA fragment.
- Inverted fragments (`reversed_frag=True`) are cross-hatched.
- Only produced for GREEN (known) GS calls.

---

## Key Design Decisions

**Largest-fragment-first ordering** ensures a consistent reference point (fragment 1 is always the largest), which is important because the genome structure database was built the same way.

**Mirror-normalisation via dnaA orientation** prevents the same biological arrangement from receiving two different GS numbers. Any profile where the dnaA fragment appears inverted is flipped and reversed before lookup.

**Binary orientation encoding** (Y) allows any combination of fragment inversions to produce a unique integer, regardless of the number of fragments, with no collisions within a given order class.

**BLAST as the homology backbone** means socru is not sensitive to small sequence variation between strains — it relies on finding the correct reference fragment, not on exact sequence identity.

**External tool dependencies** (`barrnap`, `blastn`, `makeblastdb`) are invoked via `subprocess.check_output(..., shell=True)`. All temporary files and directories are cleaned up in `__del__` methods.

---

## Test Suite

Tests are in `socru/tests/` and follow the naming pattern `*_test.py`.

Run all tests:
```bash
python3 -m unittest discover -s socru/tests/ -p '*_test.py'
```

Run a single test module:
```bash
python3 -m unittest socru.tests.GATProfile_test
```

Run with coverage:
```bash
coverage run setup.py test
```

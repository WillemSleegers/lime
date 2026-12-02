# Setup -------------------------------------------------------------------

library(tidyverse)
library(googlesheets4)
library(yaml)
library(btw)

source("r/effect-functions.r")

# Share this R session with Claude, except when run from the command line
# (r/validate-report.r)
if (interactive()) {
  btw_mcp_session()
}

# Functions ---------------------------------------------------------------

# Turn cell values into text, since a column can mix numbers and text
as_text <- function(x) {
  if (is.list(x)) {
    x <- map_chr(x, \(v) if (length(v) == 0) NA_character_ else as.character(v))
  }
  na_if(str_trim(as.character(x)), "")
}

# Turn a sheet's cells into a table. Each row gets its row number in the sheet
# (.row), so you can find a flagged problem there, and the empty rows at the
# bottom of the sheet are dropped.
sheet_table <- function(cells) {
  spread_sheet(cells, na = c("", "-")) |>
    mutate(.row = row_number() + 1, .before = 1) |>
    filter(!is.na(paper))
}

# Put every hand-entered cell of a sheet in one table, next to the codebook
# rules for its column, so the codebook checks can look at all its columns at
# once. Lookups (filled by sheet formulas) and draft columns are left out.
# Number cells also get their value as a number, or NA if it isn't one.
codebook_cells <- function(data, sheet_name) {
  data |>
    mutate(across(-c(.row, paper), as_text)) |>
    pivot_longer(-c(.row, paper), names_to = "column", values_to = "value") |>
    semi_join(
      filter(codebook_sheet_columns, sheet == sheet_name, !lookup),
      by = "column"
    ) |>
    inner_join(
      select(
        codebook_columns,
        column,
        type,
        multiple,
        required,
        min,
        max,
        status
      ),
      by = "column"
    ) |>
    filter(!status %in% "draft") |>
    mutate(
      number = if_else(
        type %in% c("integer", "number"),
        suppressWarnings(as.numeric(value)),
        NA_real_
      )
    )
}

# List the levels used in factor cells, one per row, so a cell with several
# comma-separated levels is checked level by level
factor_levels <- function(cells) {
  bind_rows(
    cells |>
      filter(type == "factor", !multiple, !is.na(value)) |>
      mutate(level = value),
    cells |>
      filter(type == "factor", multiple, !is.na(value)) |>
      mutate(level = value) |>
      separate_longer_delim(level, delim = ",")
  ) |>
    mutate(level = str_trim(level))
}

# Find duplicates: rows with the same values in the given columns, e.g. two
# studies with the same paper and study number. With na.rm = TRUE, empty
# values don't count as duplicates of each other.
check_duplicates <- function(data, ..., na.rm = FALSE) {
  if (na.rm) {
    data <- filter(data, !if_any(c(...), is.na))
  }
  data |>
    group_by(...) |>
    filter(n() > 1) |>
    ungroup() |>
    arrange(...)
}

# Find values shared across groups: values of one column that appear under
# different values of another, e.g. the same data link in different papers.
# With na.rm = TRUE, empty values are left out.
check_duplicates_across <- function(data, column, across, na.rm = FALSE) {
  if (na.rm) {
    data <- filter(data, !is.na({{ column }}))
  }
  data |>
    group_by({{ column }}) |>
    filter(n_distinct({{ across }}) > 1) |>
    ungroup() |>
    arrange({{ column }})
}

# Find missing values that a condition requires: rows where a column should
# be filled but is empty, e.g. a study that was preregistered but has no
# preregistration link
check_conditional_required <- function(data, condition, required) {
  data |>
    filter({{ condition }}, is.na({{ required }}))
}

# Find orphans: rows of data with no matching row in ref, e.g. studies of a
# paper that isn't in Paper-level
check_orphans <- function(data, ref, by) {
  data |>
    anti_join(ref, by = by)
}

# Find papers that should be coded further: papers with a given status that
# have no rows in a lower-level sheet, e.g. an included paper without studies
check_status_missing_rows <- function(papers, ref, status) {
  papers |>
    filter(paper_status %in% status) |>
    select(paper, paper_label, paper_status) |>
    check_orphans(distinct(ref, paper), by = "paper")
}

# Find rows that a paper's status rules out: rows in a lower-level sheet of
# papers with a given status, optionally only those that meet a condition,
# e.g. effects of an excluded paper
check_status_unexpected_rows <- function(
  data,
  papers,
  status,
  condition = TRUE
) {
  data |>
    left_join(select(papers, paper, paper_status), by = "paper") |>
    filter(paper_status %in% status, {{ condition }}) |>
    relocate(paper, paper_label, paper_status)
}

# Find gaps in numbering: groups whose numbers don't run 1, 2, 3, ..., e.g.
# conditions 1, 2, 4 in a study. With skip_zero = TRUE, negative numbers
# (baseline measurements) come first and there's no 0: -1, 1, 2, ...
check_sequence <- function(data, sequence_col, ..., skip_zero = FALSE) {
  data |>
    group_by(...) |>
    arrange({{ sequence_col }}, .by_group = TRUE) |>
    mutate(
      .n_neg = if (skip_zero) sum({{ sequence_col }} < 0) else 0L,
      .expected = row_number() - .n_neg - as.integer(row_number() <= .n_neg)
    ) |>
    filter(any({{ sequence_col }} != .expected)) |>
    select(-.n_neg, -.expected) |>
    ungroup()
}

# Find effects with the wrong sign: effects whose sign doesn't match the data,
# e.g. a positive effect size while the intervention's mean is lower than the
# control's
check_effect_direction <- function(effects, statistics, outcomes) {
  # In the sheet, a positive effect size means the intervention's mean (or
  # percentage, for effects like OR2DL) is higher than the control's;
  # meta-analysis.r flips it by outcome_expectation later. Groups with both a
  # mean and a percentage are compared on the mean.
  raw_stats <- statistics |>
    filter(statistic_name %in% c("M", "percentage")) |>
    mutate(priority = if_else(statistic_name == "M", 1L, 2L)) |>
    group_by(paper, study, outcome, statistics) |>
    slice_min(priority, n = 1, with_ties = FALSE) |>
    ungroup() |>
    select(
      paper,
      study,
      outcome,
      statistics,
      statistic_name,
      value = statistic_value
    )

  # Leave out difference-in-differences effects, which compare more than two
  # groups, effects whose kind has no sign (eta squared), and effects of zero
  effects |>
    filter(
      is.na(intervention_statistics_2),
      !effect_size_name %in% c("eta squared", "partial eta squared"),
      effect_size != 0
    ) |>
    left_join(
      distinct(outcomes, paper, study, outcome, outcome_expectation),
      by = c("paper", "study", "outcome")
    ) |>
    left_join(
      select(
        raw_stats,
        paper,
        study,
        outcome,
        statistics,
        statistic_name_1 = statistic_name,
        value_1 = value
      ),
      by = c(
        "paper",
        "study",
        "outcome",
        "intervention_statistics_1" = "statistics"
      )
    ) |>
    left_join(
      select(
        raw_stats,
        paper,
        study,
        outcome,
        statistics,
        statistic_name_2 = statistic_name,
        value_2 = value
      ),
      by = c("paper", "study", "outcome", "control_statistics_1" = "statistics")
    ) |>
    filter(
      !is.na(value_1),
      !is.na(value_2),
      !is.na(effect_size),
      value_1 != value_2
    ) |>
    mutate(
      raw_direction = sign(value_1 - value_2),
      effect_sign = sign(effect_size)
    ) |>
    filter(effect_sign != raw_direction) |>
    select(
      paper,
      paper_label,
      study,
      outcome,
      effect,
      outcome_expectation,
      statistic_name_1,
      value_1,
      statistic_name_2,
      value_2,
      effect_size,
      raw_direction,
      effect_sign
    )
}

# Find formula errors, such as #REF! or #N/A, in rows that have a paper. In a
# sheet's table these are just empty, so they're found in its cells. The empty
# rows at the bottom of each sheet always have them, so they're left out.
check_formula_errors <- function(cells, data) {
  columns <- tibble(column = setdiff(names(data), ".row")) |>
    mutate(col = row_number())

  cells |>
    mutate(
      error = map_chr(
        cell,
        \(x) x$effectiveValue$errorValue$type %||% NA_character_
      )
    ) |>
    filter(!is.na(error)) |>
    select(.row = row, col, error) |>
    inner_join(select(data, .row, paper), by = ".row") |>
    left_join(columns, by = "col") |>
    select(.row, paper, column, error)
}

# Find cells shown as dates, in rows that have a paper. The codebook has no
# date columns, so these are values that Sheets turned into a date when they
# were typed, e.g. the scale "1-7" stored as 7 January. Retyping them doesn't
# help; format the cells as plain text first.
check_dates <- function(cells, data) {
  columns <- tibble(column = setdiff(names(data), ".row")) |>
    mutate(col = row_number())

  cells |>
    mutate(
      format = map_chr(
        cell,
        \(x) x$effectiveFormat$numberFormat$type %||% NA_character_
      ),
      shown = map_chr(cell, \(x) x$formattedValue %||% NA_character_)
    ) |>
    filter(format %in% c("DATE", "DATE_TIME", "TIME"), !is.na(shown)) |>
    select(.row = row, col, shown) |>
    inner_join(select(data, .row, paper), by = ".row") |>
    left_join(columns, by = "col") |>
    select(.row, paper, column, shown)
}

# Find text with extra spaces: two spaces in a row, or a space at the start or
# end, in rows that have a paper. Lookups repeat the text of the cell they look
# up, so only hand-entered columns are checked.
check_spaces <- function(cells, data, sheet_name) {
  columns <- tibble(column = setdiff(names(data), ".row")) |>
    mutate(col = row_number())
  lookups <- codebook_sheet_columns |>
    filter(sheet == sheet_name, lookup) |>
    pull(column)

  cells |>
    mutate(
      text = map_chr(
        cell,
        \(x) x$effectiveValue$stringValue %||% NA_character_
      )
    ) |>
    filter(str_detect(text, "^ | $|  ")) |>
    select(.row = row, col, text) |>
    inner_join(select(data, .row, paper), by = ".row") |>
    left_join(columns, by = "col") |>
    filter(!column %in% lookups) |>
    select(.row, paper, column, text)
}

# Find lookups that aren't the expected formula, e.g. because the formula was
# typed over with its value, in rows that have a paper. expected is the
# formula with {row} for the row number. The cells read below don't include
# formulas, so only this column's formulas are read here.
check_lookup_formula <- function(data, ss, sheet_name, column, expected) {
  letter <- cellranger::num_to_letter(match(column, names(data)) - 1)

  response <- request_generate(
    "sheets.spreadsheets.get",
    params = list(
      spreadsheetId = as.character(as_sheets_id(ss)),
      ranges = paste0("'", sheet_name, "'!", letter, ":", letter),
      fields = "sheets.data.rowData.values.userEnteredValue"
    )
  ) |>
    request_make() |>
    gargle::response_process()

  rows <- response$sheets[[1]]$data[[1]]$rowData

  tibble(
    .row = seq_along(rows),
    formula = map_chr(
      rows,
      \(x) {
        pluck(
          x,
          "values",
          1,
          "userEnteredValue",
          "formulaValue",
          .default = NA_character_
        )
      }
    )
  ) |>
    right_join(select(data, .row, paper, all_of(column)), by = ".row") |>
    mutate(
      expected = str_replace_all(expected, fixed("{row}"), as.character(.row))
    ) |>
    filter(is.na(formula) | formula != expected) |>
    select(.row, paper, all_of(column), formula, expected)
}

# Find links that are malformed or may not open: links that don't start with
# https://, or that have a space, end in punctuation, or have an empty OSF
# view-only key ("?view_only=")
check_urls <- function(cells) {
  cells |>
    filter(
      type == "url",
      !is.na(value),
      !str_detect(value, "^https://") |
        str_detect(value, "\\s|[.,;:)]$|view_only=?$")
    ) |>
    select(.row, paper, column, value)
}

# Codebook ----------------------------------------------------------------

# Read the codebook, which defines each sheet's columns and the values they
# allow
codebook <- read_yaml("codebook.yaml")

# List the sheet tabs in the codebook, with their columns and lookups
codebook_sheets <- tibble(
  sheet = names(codebook$sheets),
  definition = codebook$sheets
) |>
  unnest_wider(definition)

# List each sheet's columns in the order the codebook gives them, and mark
# those filled by a sheet formula (lookups)
codebook_sheet_columns <- codebook_sheets |>
  select(sheet, column = columns, lookups) |>
  unnest_longer(column) |>
  mutate(
    position = row_number(),
    lookup = map2_lgl(column, lookups, `%in%`),
    .by = sheet
  ) |>
  select(-lookups)

# Turn the codebook's column definitions into a table, so the checks below
# can look up each column's type, levels, range, and whether it's required.
# multiple and required are only in the yaml when true, so columns without
# them get NA; replace NA with FALSE instead.
codebook_columns <- tibble(
  column = names(codebook$columns),
  definition = codebook$columns
) |>
  unnest_wider(definition) |>
  mutate(multiple = multiple %in% TRUE, required = required %in% TRUE)

# List the allowed values of each factor column, one row per value, e.g.
# study_design with "between", "within", "mixed", and "crossover". A level
# can be a plain string or have extra fields, so plain ones are turned into
# the same shape first.
codebook_levels <- codebook_columns |>
  select(column, level = levels) |>
  mutate(level = map(level, as.list)) |>
  unnest_longer(level) |>
  mutate(level = map(level, \(x) if (is.list(x)) x else list(value = x))) |>
  unnest_wider(level) |>
  mutate(value = as.character(value))

# List the requires rules: which level needs which level in another column,
# e.g. product_subtype "beef" needs product_type "meat". A level that allows
# several other levels gets one row for each.
codebook_requires <- codebook_levels |>
  select(column, value, requires) |>
  filter(!map_lgl(requires, is.null)) |>
  unnest_longer(
    requires,
    indices_to = "other_column",
    values_to = "other_level"
  ) |>
  unnest_longer(other_level)

# Import data -------------------------------------------------------------

url <- "https://docs.google.com/spreadsheets/"
url_id <- "d/1asBfkq4AkTtdcb_yZTkN685LVeV5DYHNrO83g9N5HCU/"
sheet_url <- paste0(url, url_id)

# Read every cell of each sheet. The cells are kept, because formula errors
# (#REF!, #N/A) only show up there.
paper_sheet <- range_read_cells(sheet_url, sheet = "Paper-level")
study_sheet <- range_read_cells(sheet_url, sheet = "Study-level")
condition_sheet <- range_read_cells(sheet_url, sheet = "Condition-level")
outcome_sheet <- range_read_cells(sheet_url, sheet = "Outcome-level")
sample_sheet <- range_read_cells(sheet_url, sheet = "Sample-level")
statistics_sheet <- range_read_cells(sheet_url, sheet = "Statistics-level")
effects_sheet <- range_read_cells(sheet_url, sheet = "Effects-level")

# Turn each sheet into a table
papers <- sheet_table(paper_sheet)
studies <- sheet_table(study_sheet)
conditions <- sheet_table(condition_sheet)
outcomes <- sheet_table(outcome_sheet)
samples <- sheet_table(sample_sheet)
statistics <- sheet_table(statistics_sheet)
effects <- sheet_table(effects_sheet)

# Read the reviews and meta-reviews that papers were found through
reviews <- read_sheet(
  sheet_url,
  sheet = "Meta-reviews & reviews",
  na = c("", "-", "NA")
)

# Validation: Paper-level ------------------------------------------------

# Find columns in the codebook but not in the sheet, and the other way around
paper_columns <- tibble(column = setdiff(names(papers), ".row")) |>
  mutate(position = row_number())
paper_codebook_columns <- codebook_sheet_columns |>
  filter(sheet == "Paper-level") |>
  select(column, position)

anti_join(paper_codebook_columns, paper_columns, by = "column")
anti_join(paper_columns, paper_codebook_columns, by = "column")

# Find columns that both have, but in a different order
inner_join(
  paper_columns,
  paper_codebook_columns,
  by = "column",
  suffix = c("_sheet", "_codebook")
) |>
  filter(rank(position_sheet) != rank(position_codebook))

check_formula_errors(paper_sheet, papers)
check_dates(paper_sheet, papers)
check_spaces(paper_sheet, papers, "Paper-level")

paper_cells <- codebook_cells(papers, "Paper-level")
paper_factors <- factor_levels(paper_cells)

# Find required cells that are empty
paper_cells |>
  filter(required, is.na(value)) |>
  select(.row, paper, column)

# Find number cells that aren't a number, aren't a whole number (for
# integers), or are outside the allowed range
paper_cells |>
  filter(type %in% c("integer", "number"), !is.na(value), is.na(number)) |>
  select(.row, paper, column, value)

paper_cells |>
  filter(type == "integer", number %% 1 != 0) |>
  select(.row, paper, column, value)

paper_cells |>
  filter(number < min | number > max) |>
  select(.row, paper, column, value, min, max)

# Find links that don't start with http(s)://
paper_cells |>
  filter(type == "url", !is.na(value), !str_detect(value, "^https?://")) |>
  select(.row, paper, column, value)

# Find levels that aren't in the codebook
paper_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  count(column, level, sort = TRUE)

paper_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  select(.row, paper, column, value)

# Find levels whose requires rule isn't met, e.g. product subtype "beef"
# without product type "meat" in the same row
paper_factors |>
  select(.row, paper, column, level) |>
  inner_join(
    codebook_requires,
    by = c("column", "level" = "value"),
    relationship = "many-to-many"
  ) |>
  left_join(
    paper_factors |>
      select(.row, other_column = column, other_level = level) |>
      mutate(found = TRUE),
    by = c(".row", "other_column", "other_level")
  ) |>
  summarise(
    ok = any(found %in% TRUE),
    allowed = paste(other_level, collapse = " or "),
    .by = c(.row, paper, column, level, other_column)
  ) |>
  filter(!ok) |>
  left_join(
    select(paper_cells, .row, other_column = column, other_value = value),
    by = c(".row", "other_column")
  ) |>
  select(-ok)

# Find included reviews that aren't a paper_in_paper level with the same
# reference, and the other way around. Meta-reviews led to reviews, not to
# papers, so they aren't levels.
reviews_included <- reviews |>
  filter(status == "included", `source type` != "meta-review") |>
  select(value = label, reference)

paper_in_paper_levels <- codebook_levels |>
  filter(column == "paper_in_paper", value != "Other") |>
  select(value, description)

full_join(reviews_included, paper_in_paper_levels, by = "value") |>
  filter(
    is.na(reference) |
      is.na(description) |
      str_squish(reference) != str_squish(description)
  )

check_duplicates(papers, paper)
check_duplicates(papers, paper_label)

# Find duplicate titles, ignoring case and punctuation
papers |>
  mutate(
    title = paper_title |>
      str_to_lower() |>
      str_remove_all("[^a-z0-9 ]") |>
      str_squish()
  ) |>
  check_duplicates(title, na.rm = TRUE) |>
  select(.row, paper, paper_label, paper_title)

# Find titles in Title Case rather than sentence case: most longer words after
# the first start with a capital. Text in parentheses is left out, since it's
# often a spelled-out acronym. Titles full of names (projects, reports) show
# up here too. Paper 109's title starts with the name of the center that
# published it; it's skipped for as long as the title stays the same.
papers |>
  filter(
    !(paper == 109 &
      paper_title %in%
        "The Johns Hopkins Center for a Livable Future: Sodexo Meatless Monday survey results")
  ) |>
  select(.row, paper, paper_label, paper_title) |>
  mutate(
    word = paper_title |>
      str_remove_all("\\([^)]*\\)") |>
      str_remove("^\\S+\\s*")
  ) |>
  separate_longer_delim(word, delim = " ") |>
  mutate(word = str_remove_all(word, "^[^\\p{L}]+|[^\\p{L}]+$")) |>
  filter(str_length(word) > 3) |>
  summarise(
    words = n(),
    capitalized = mean(str_detect(word, "^\\p{Lu}")),
    .by = c(.row, paper, paper_label, paper_title)
  ) |>
  filter(words >= 3, capitalized >= 0.8)

# Find titles that end with a period (except abbreviations like "U.K."), have
# a lowercase word after a colon, or use curly quotes
papers |>
  filter(
    str_detect(paper_title, "(?<!\\b\\p{Lu})\\.$") |
      str_detect(paper_title, ": \\p{Ll}") |
      str_detect(paper_title, "[‘’“”]")
  ) |>
  select(.row, paper, paper_label, paper_title)

# Find titles with spacing problems: a space before punctuation
# ("Hochschulmensa : Fleisch"), a double space, or no space after a sentence
# ("intake.\"Five") or a comma
papers |>
  filter(
    str_detect(paper_title, " [:;,?!.]|  ") |
      str_detect(paper_title, "\\p{Ll}{2}[.?!:;](\\p{L}|[\"']\\p{L})|,\\p{L}")
  ) |>
  select(.row, paper, paper_label, paper_title)

# Find duplicate links, ignoring http(s), www, dx., case, and a trailing
# slash
papers |>
  mutate(
    link = paper_link |>
      str_to_lower() |>
      str_remove("^https?://(dx\\.)?(www\\.)?") |>
      str_remove("/$")
  ) |>
  check_duplicates(link, na.rm = TRUE) |>
  select(.row, paper, paper_label, paper_link)

# Find links with a DOI that aren't written as "https://doi.org/10.xxxx/...",
# e.g. dx.doi.org, a publisher's page, or a tracking suffix like ?urlappend=
papers |>
  filter(
    str_detect(paper_link, "10\\.\\d{4,9}/"),
    !str_detect(paper_link, "^https://doi\\.org/10\\.\\d{4,9}/[^?#\\s]+$")
  ) |>
  select(.row, paper, paper_label, paper_link)

# Find years after this year (the codebook checks the minimum)
papers |>
  filter(paper_year > year(today())) |>
  select(.row, paper, paper_label, paper_year)

# Find labels that don't look like "Author (2020)", "Author & Author (2020)",
# or "Author et al. (2020a)", with "&" rather than "and"
papers |>
  filter(
    !str_detect(paper_label, "^\\S.* \\(\\d{4}[a-z]?\\)$") |
      str_detect(paper_label, " and |\\Set al\\.|et al(?!\\.)|et a\\.")
  ) |>
  select(.row, paper, paper_label)

# Find labels whose year isn't paper_year
papers |>
  mutate(
    label_year = as.numeric(str_extract(paper_label, "\\d{4}(?=[a-z]?\\)$)"))
  ) |>
  filter(label_year != paper_year) |>
  select(.row, paper, paper_label, paper_year)

# Find labels whose first author isn't the first author in paper_authors.
# Names with particles can be written either way round ("da Silva" vs
# "Rocha Possidónio da Silva"), so one may end with the other. Organizations
# as authors show up here too.
papers |>
  mutate(
    label_author = str_to_lower(str_extract(
      paper_label,
      "^.*?(?= et a| & | and | \\()"
    )),
    first_author = str_to_lower(str_extract(paper_authors, "^[^,;]+"))
  ) |>
  filter(
    !str_ends(label_author, fixed(first_author)),
    !str_ends(first_author, fixed(label_author))
  ) |>
  select(.row, paper, paper_label, paper_authors)

# Find paper_authors not written as "Last, F. M.; Last, F.": each author
# separated by "; ", with a comma between last name and initials, and an
# optional Jr. or Sr. Authors with the same last name and initials get their
# first name in brackets, as APA does: "Ahmed, S. [Saifuddin]". Organizations
# are names without a comma, but not ones that end in initials ("Lea E").
# Truncated lists ("et al.", "…") show up too.
papers |>
  select(.row, paper, paper_label, paper_authors) |>
  mutate(author = paper_authors) |>
  separate_longer_delim(author, delim = "; ") |>
  mutate(
    person = str_detect(
      author,
      "^\\S[^,;&]*, \\p{Lu}\\.(-\\p{Lu}\\.)?( \\p{Lu}\\.(-\\p{Lu}\\.)?)*( \\[[^\\]]+\\])?(, (Jr|Sr)\\.)?$"
    ),
    organization = str_detect(author, "^\\p{L}[^,;&]*\\S$") &
      !str_detect(author, "\\s(\\p{Lu}\\.?-?){1,3}$|et al|…")
  ) |>
  filter(!person, !organization) |>
  distinct(.row, paper, paper_label, paper_authors)

# Find authors listed twice in the same paper
papers |>
  select(.row, paper, paper_label, paper_authors) |>
  mutate(author = paper_authors) |>
  separate_longer_delim(author, delim = "; ") |>
  filter(n() > 1, .by = c(.row, author)) |>
  distinct(.row, paper, paper_label, paper_authors)

# Find garbled characters in authors and titles, such as a loose diaeresis
# ("Ma¨ kela¨"), "€" for "ö", or a ligature ("ﬀ") from copying out of a PDF
papers |>
  filter(
    str_detect(paper_authors, "[¨´`€\\x{FB00}-\\x{FB06}\\x{FFFD}]") |
      str_detect(paper_title, "[¨´`€\\x{FB00}-\\x{FB06}\\x{FFFD}]")
  ) |>
  select(.row, paper, paper_label, paper_authors, paper_title)

# Validation: Study-level ------------------------------------------------

# Find columns in the codebook but not in the sheet, and the other way around
study_columns <- tibble(column = setdiff(names(studies), ".row")) |>
  mutate(position = row_number())
study_codebook_columns <- codebook_sheet_columns |>
  filter(sheet == "Study-level") |>
  select(column, position)

anti_join(study_codebook_columns, study_columns, by = "column")
anti_join(study_columns, study_codebook_columns, by = "column")

# Find columns that both have, but in a different order
inner_join(
  study_columns,
  study_codebook_columns,
  by = "column",
  suffix = c("_sheet", "_codebook")
) |>
  filter(rank(position_sheet) != rank(position_codebook))

check_formula_errors(study_sheet, studies)
check_dates(study_sheet, studies)
check_spaces(study_sheet, studies, "Study-level")

check_lookup_formula(
  studies,
  sheet_url,
  "Study-level",
  "paper_label",
  "=FILTER('Paper-level'!B:B, 'Paper-level'!A:A=A{row})"
)

study_cells <- codebook_cells(studies, "Study-level")
study_factors <- factor_levels(study_cells)

# Find required cells that are empty
study_cells |>
  filter(required, is.na(value)) |>
  select(.row, paper, column)

# Find number cells that aren't a number, aren't a whole number (for
# integers), or are outside the allowed range
study_cells |>
  filter(type %in% c("integer", "number"), !is.na(value), is.na(number)) |>
  select(.row, paper, column, value)

study_cells |>
  filter(type == "integer", number %% 1 != 0) |>
  select(.row, paper, column, value)

study_cells |>
  filter(number < min | number > max) |>
  select(.row, paper, column, value, min, max)

check_urls(study_cells)

# Find levels that aren't in the codebook
study_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  count(column, level, sort = TRUE)

study_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  select(.row, paper, column, value)

check_duplicates(studies, paper, study)

# Find studies of a paper that isn't in Paper-level
check_orphans(studies, papers, by = "paper") |>
  select(.row, paper, paper_label, study)

# Find between-subjects studies whose study_n is smaller than the n behind
# their pooled effects: the conditions' n summed, at the earliest time of each
# outcome (as in meta-analysis.r). A condition split over several samples
# counts with its largest group. A sample counts once, even when it's coded
# as two conditions (e.g. paper 124 has one group as the intervention in one
# effect and as the control in another). Other designs are skipped, since the
# same participants can be in several conditions. When a paper only reports
# the total, each condition's n is the total split evenly and rounded, so the
# sum may exceed study_n by up to half a participant per sample.
# Paper 1060 is skipped for as long as its study_n stays 471: its "no info"
# condition is the sum of three incentive conditions (a 2 x 3 design coded
# both as main effects and as cells), so the sum counts them twice.
effects |>
  filter(effect_exclude == "no") |>
  filter(
    intervention_time_1 == min(intervention_time_1),
    .by = c(paper, study, outcome)
  ) |>
  pivot_longer(
    c(intervention_statistics_1, control_statistics_1),
    values_to = "statistics"
  ) |>
  distinct(paper, study, outcome, statistics) |>
  inner_join(
    statistics |>
      filter(statistic_name == "n") |>
      distinct(paper, statistics, condition, sample, n = statistic_value),
    by = c("paper", "statistics")
  ) |>
  slice_max(
    n,
    n = 1,
    with_ties = FALSE,
    by = c(paper, study, outcome, condition)
  ) |>
  distinct(paper, study, outcome, sample, n) |>
  summarize(
    analyzed_n = sum(n),
    samples = n(),
    .by = c(paper, study, outcome)
  ) |>
  slice_max(analyzed_n, n = 1, with_ties = FALSE, by = c(paper, study)) |>
  inner_join(
    filter(studies, study_design == "between"),
    by = c("paper", "study")
  ) |>
  filter(
    analyzed_n - study_n > samples / 2,
    !(paper == 1060 & study_n %in% 471)
  ) |>
  select(.row, paper, paper_label, study, study_n, outcome, analyzed_n)

# Find between-subjects and mixed studies with only one condition, since both
# compare different participants across conditions; a pre-post study with one
# group is within-subjects
conditions |>
  count(paper, study, name = "conditions") |>
  filter(conditions == 1) |>
  inner_join(
    filter(studies, study_design %in% c("between", "mixed")),
    by = c("paper", "study")
  ) |>
  select(.row, paper, paper_label, study, study_design, conditions)

# Find between-subjects studies with effects that compare a condition with
# itself at another time, which suggests a within or mixed design
studies |>
  filter(study_design == "between") |>
  semi_join(
    filter(
      effects,
      intervention_condition == control_condition,
      is.na(intervention_statistics_2)
    ),
    by = c("paper", "study")
  ) |>
  select(.row, paper, paper_label, study)

# Find within-subjects studies whose conditions differ a lot in n (the largest
# more than 1.5 times the smallest) at the same outcome and time. The same
# participants should be in every condition, so this suggests different
# people per condition, as in sales from different periods, and a between
# design. A condition split over several samples counts with its largest
# group; only the biggest difference of each study is shown.
statistics |>
  filter(statistic_name == "n") |>
  summarize(
    n = max(statistic_value),
    .by = c(paper, study, outcome, time_1, condition)
  ) |>
  summarize(
    min_n = min(n),
    max_n = max(n),
    .by = c(paper, study, outcome, time_1)
  ) |>
  filter(max_n > 1.5 * min_n) |>
  slice_max(max_n / min_n, n = 1, with_ties = FALSE, by = c(paper, study)) |>
  inner_join(
    filter(studies, study_design == "within"),
    by = c("paper", "study")
  ) |>
  select(.row, paper, paper_label, study, outcome, time_1, min_n, max_n)

# Find the same preregistration or data link in different papers
check_duplicates_across(
  studies,
  study_preregistration_link,
  paper,
  na.rm = TRUE
)
check_duplicates_across(studies, study_data_link, paper, na.rm = TRUE)

# Find preregistration and data links that are missing although the study
# says it was preregistered or its data are available, or that are there
# although it says not
check_conditional_required(
  studies,
  study_preregistered == "yes",
  study_preregistration_link
)

# Paper 494 links to a registration made after the study, so it wasn't
# preregistered; it's skipped for as long as the link stays the same.
studies |>
  filter(
    study_preregistered == "no",
    !is.na(study_preregistration_link),
    !(paper == 494 &
      study_preregistration_link %in%
        "https://clinicaltrials.gov/study/NCT06554743")
  ) |>
  select(.row, paper, paper_label, study, study_preregistration_link)

check_conditional_required(
  studies,
  study_data_available == "yes",
  study_data_link
)

# Paper 58 links to data that need permission to access, so they aren't
# available; it's skipped for as long as the link stays the same.
studies |>
  filter(
    study_data_available == "no",
    !is.na(study_data_link),
    !(paper == 58 & study_data_link %in% "https://osf.io/7kx8u")
  ) |>
  select(.row, paper, paper_label, study, study_data_link)

# Validation: Condition-level --------------------------------------------

# Find columns in the codebook but not in the sheet, and the other way around
condition_columns <- tibble(column = setdiff(names(conditions), ".row")) |>
  mutate(position = row_number())
condition_codebook_columns <- codebook_sheet_columns |>
  filter(sheet == "Condition-level") |>
  select(column, position)

anti_join(condition_codebook_columns, condition_columns, by = "column")
anti_join(condition_columns, condition_codebook_columns, by = "column")

# Find columns that both have, but in a different order
inner_join(
  condition_columns,
  condition_codebook_columns,
  by = "column",
  suffix = c("_sheet", "_codebook")
) |>
  filter(rank(position_sheet) != rank(position_codebook))

check_formula_errors(condition_sheet, conditions)
check_dates(condition_sheet, conditions)
check_spaces(condition_sheet, conditions, "Condition-level")

condition_cells <- codebook_cells(conditions, "Condition-level")
condition_factors <- factor_levels(condition_cells)

# Find required cells that are empty
condition_cells |>
  filter(required, is.na(value)) |>
  select(.row, paper, column)

# Find number cells that aren't a number, aren't a whole number (for
# integers), or are outside the allowed range
condition_cells |>
  filter(type %in% c("integer", "number"), !is.na(value), is.na(number)) |>
  select(.row, paper, column, value)

condition_cells |>
  filter(type == "integer", number %% 1 != 0) |>
  select(.row, paper, column, value)

condition_cells |>
  filter(number < min | number > max) |>
  select(.row, paper, column, value, min, max)

# Find levels that aren't in the codebook
condition_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  count(column, level, sort = TRUE)

condition_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  select(.row, paper, column, value)

check_duplicates(conditions, paper, study, condition)

# Find conditions of a study that isn't in Study-level
check_orphans(conditions, studies, by = c("paper", "study")) |>
  select(.row, paper, paper_label, study, condition)

# Find studies whose conditions aren't numbered 1, 2, 3, ...
check_sequence(conditions, condition, paper, study) |>
  select(.row, paper, paper_label, study, condition)

# Find conditions with the same label in a study, which makes them hard to
# tell apart in Statistics-level, Effects-level, and the app
check_duplicates(conditions, paper, study, condition_label) |>
  select(.row, paper, paper_label, study, condition, condition_label)

# Find interventions without a number of interventions, components,
# duration, mechanism, or medium
conditions |>
  filter(
    condition_category == "intervention",
    is.na(intervention_count) |
      is.na(intervention_multicomponent) |
      is.na(intervention_duration) |
      is.na(intervention_mechanism) |
      is.na(intervention_medium)
  ) |>
  select(
    .row,
    paper,
    paper_label,
    study,
    condition,
    intervention_count,
    intervention_multicomponent,
    intervention_duration,
    intervention_mechanism,
    intervention_medium
  )

# Find interventions whose components don't match their mechanisms: "yes"
# (multicomponent) with one mechanism, or "no" with more than one. These are
# worth a second look but not necessarily mistakes, since multicomponent is a
# judgment call that doesn't have to follow the mechanisms (see the codebook).
conditions |>
  mutate(n_mechanisms = str_count(intervention_mechanism, ",") + 1) |>
  filter(
    intervention_multicomponent == "yes" &
      n_mechanisms == 1 |
      intervention_multicomponent == "no" & n_mechanisms > 1
  ) |>
  select(
    .row,
    paper,
    paper_label,
    study,
    condition,
    condition_label,
    intervention_multicomponent,
    intervention_mechanism
  )

# Find controls with intervention details, which only interventions have
conditions |>
  filter(
    condition_category == "control",
    !is.na(intervention_count) |
      !is.na(intervention_multicomponent) |
      !is.na(intervention_duration) |
      !is.na(intervention_mechanism) |
      !is.na(intervention_medium)
  ) |>
  select(
    .row,
    paper,
    paper_label,
    study,
    condition,
    condition_label,
    intervention_count,
    intervention_multicomponent,
    intervention_duration,
    intervention_mechanism,
    intervention_medium
  )

# Find study designs that differ from the study's design in Study-level,
# e.g. because the lookup formula was typed over
conditions |>
  left_join(
    select(studies, paper, study, study_design_study = study_design),
    by = c("paper", "study")
  ) |>
  filter(!is.na(study_design_study), study_design != study_design_study) |>
  select(.row, paper, paper_label, study, study_design, study_design_study)

# Validation: Outcome-level ----------------------------------------------

# Find columns in the codebook but not in the sheet, and the other way around
outcome_columns <- tibble(column = setdiff(names(outcomes), ".row")) |>
  mutate(position = row_number())
outcome_codebook_columns <- codebook_sheet_columns |>
  filter(sheet == "Outcome-level") |>
  select(column, position)

anti_join(outcome_codebook_columns, outcome_columns, by = "column")
anti_join(outcome_columns, outcome_codebook_columns, by = "column")

# Find columns that both have, but in a different order
inner_join(
  outcome_columns,
  outcome_codebook_columns,
  by = "column",
  suffix = c("_sheet", "_codebook")
) |>
  filter(rank(position_sheet) != rank(position_codebook))

check_formula_errors(outcome_sheet, outcomes)
check_dates(outcome_sheet, outcomes)
check_spaces(outcome_sheet, outcomes, "Outcome-level") |>
  print(n = Inf)

check_lookup_formula(
  outcomes,
  sheet_url,
  "Outcome-level",
  "paper_label",
  "=FILTER('Paper-level'!B:B, 'Paper-level'!A:A=A{row})"
)

outcome_cells <- codebook_cells(outcomes, "Outcome-level")
outcome_factors <- factor_levels(outcome_cells)

# Find required cells that are empty
outcome_cells |>
  filter(required, is.na(value)) |>
  select(.row, paper, column)

# Find number cells that aren't a number, aren't a whole number (for
# integers), or are outside the allowed range
outcome_cells |>
  filter(type %in% c("integer", "number"), !is.na(value), is.na(number)) |>
  select(.row, paper, column, value)

outcome_cells |>
  filter(type == "integer", number %% 1 != 0) |>
  select(.row, paper, column, value)

outcome_cells |>
  filter(number < min | number > max) |>
  select(.row, paper, column, value, min, max)

# Find levels that aren't in the codebook
outcome_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  count(column, level, sort = TRUE)

outcome_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  select(.row, paper, column, value)

# Find levels whose requires rule isn't met, e.g. product subtype "beef"
# without product type "meat" in the same row
outcome_factors |>
  select(.row, paper, column, level) |>
  inner_join(
    codebook_requires,
    by = c("column", "level" = "value"),
    relationship = "many-to-many"
  ) |>
  left_join(
    outcome_factors |>
      select(.row, other_column = column, other_level = level) |>
      mutate(found = TRUE),
    by = c(".row", "other_column", "other_level")
  ) |>
  summarise(
    ok = any(found %in% TRUE),
    allowed = paste(other_level, collapse = " or "),
    .by = c(.row, paper, column, level, other_column)
  ) |>
  filter(!ok) |>
  left_join(
    select(outcome_cells, .row, other_column = column, other_value = value),
    by = c(".row", "other_column")
  ) |>
  select(-ok)

check_duplicates(outcomes, paper, study, outcome, time)

# Find outcomes of a study that isn't in Study-level
check_orphans(outcomes, studies, by = c("paper", "study")) |>
  select(.row, paper, paper_label, study, outcome, time)

# Find outcomes whose times aren't numbered 1, 2, 3, ..., with negative
# numbers for baseline measurements and no 0
check_sequence(outcomes, time, paper, study, outcome, skip_zero = TRUE) |>
  select(.row, paper, paper_label, study, outcome, time, time_label)

# Find outcomes with several measurement points but no time label, which
# makes the measurement points hard to tell apart
outcomes |>
  mutate(n_times = n(), .by = c(paper, study, outcome)) |>
  check_conditional_required(n_times > 1, time_label) |>
  select(.row, paper, paper_label, study, outcome, time)

# Find studies whose outcomes aren't numbered 1, 2, 3, ...
outcomes |>
  distinct(paper, paper_label, study, outcome) |>
  check_sequence(outcome, paper, study)

# Find outcomes with the same label in a study, which makes them hard to tell
# apart in Statistics-level, Effects-level, and the app
outcomes |>
  distinct(paper, paper_label, study, outcome, outcome_label) |>
  check_duplicates(paper, study, outcome_label)

# Find outcomes with the same description in a study, e.g. because a
# description was copied from the row above and not changed
outcomes |>
  distinct(paper, paper_label, study, outcome, outcome_description) |>
  check_duplicates(paper, study, outcome_description, na.rm = TRUE)

# Find outcomes coded differently at different times, e.g. a different
# category at baseline than at follow-up. The description can differ, e.g. to
# say how a follow-up was measured.
outcomes |>
  select(
    paper,
    paper_label,
    study,
    outcome,
    outcome_label,
    outcome_expectation,
    outcome_category,
    outcome_subcategory,
    outcome_measurement_type,
    outcome_product_type,
    outcome_product_subtype,
    outcome_is_suboutcome,
    outcome_scale
  ) |>
  pivot_longer(
    -c(paper, paper_label, study, outcome),
    names_to = "column",
    values_transform = as.character
  ) |>
  summarise(
    values = paste(unique(value), collapse = " | "),
    n_values = n_distinct(value),
    .by = c(paper, paper_label, study, outcome, column)
  ) |>
  filter(n_values > 1) |>
  select(-n_values)

# Find days since the intervention where the minimum is above the maximum, or
# that don't match the time: baseline measurements (negative times) can't be
# after the intervention, and follow-ups (positive times) can't be before it
outcomes |>
  filter(
    outcome_days_since_intervention_min > outcome_days_since_intervention_max |
      time < 0 &
        (outcome_days_since_intervention_min > 0 |
          outcome_days_since_intervention_max > 0) |
      time > 0 &
        (outcome_days_since_intervention_min < 0 |
          outcome_days_since_intervention_max < 0)
  ) |>
  select(
    .row,
    paper,
    paper_label,
    outcome,
    time,
    time_label,
    outcome_days_since_intervention_min,
    outcome_days_since_intervention_max
  )

# Validation: Sample-level -----------------------------------------------

# Find columns in the codebook but not in the sheet, and the other way around
sample_columns <- tibble(column = setdiff(names(samples), ".row")) |>
  mutate(position = row_number())
sample_codebook_columns <- codebook_sheet_columns |>
  filter(sheet == "Sample-level") |>
  select(column, position)

anti_join(sample_codebook_columns, sample_columns, by = "column")
anti_join(sample_columns, sample_codebook_columns, by = "column")

# Find columns that both have, but in a different order
inner_join(
  sample_columns,
  sample_codebook_columns,
  by = "column",
  suffix = c("_sheet", "_codebook")
) |>
  filter(rank(position_sheet) != rank(position_codebook))

check_formula_errors(sample_sheet, samples)
check_dates(sample_sheet, samples)
check_spaces(sample_sheet, samples, "Sample-level")

check_lookup_formula(
  samples,
  sheet_url,
  "Sample-level",
  "paper_label",
  "=FILTER('Paper-level'!B:B, 'Paper-level'!A:A=A{row})"
)

sample_cells <- codebook_cells(samples, "Sample-level")
sample_factors <- factor_levels(sample_cells)

# Find required cells that are empty
sample_cells |>
  filter(required, is.na(value)) |>
  select(.row, paper, column)

# Find number cells that aren't a number, aren't a whole number (for
# integers), or are outside the allowed range
sample_cells |>
  filter(type %in% c("integer", "number"), !is.na(value), is.na(number)) |>
  select(.row, paper, column, value)

sample_cells |>
  filter(type == "integer", number %% 1 != 0) |>
  select(.row, paper, column, value)

sample_cells |>
  filter(number < min | number > max) |>
  select(.row, paper, column, value, min, max)

# Find levels that aren't in the codebook
sample_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  count(column, level, sort = TRUE)

sample_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  select(.row, paper, column, value)

check_duplicates(samples, paper, study, sample)

# Find samples of a study that isn't in Study-level
check_orphans(samples, studies, by = c("paper", "study")) |>
  select(.row, paper, paper_label, study, sample)

# Find studies without a "(total)" sample
check_orphans(
  distinct(studies, paper, paper_label, study),
  filter(samples, str_starts(sample_label, "\\(total\\)")),
  by = c("paper", "study")
)

# Find studies whose samples aren't numbered 1, 2, 3, ...
check_sequence(samples, sample, paper, study) |>
  select(.row, paper, paper_label, study, sample, sample_label)

# Find samples with the same label in a study, e.g. two "(total)" samples
# where one should be "(total) - follow-up"
check_duplicates(samples, paper, study, sample_label) |>
  select(.row, paper, paper_label, study, sample, sample_label)

# Read ages and gender percentages as numbers. Text like "60+" can't be
# compared and is already reported by the codebook checks.
samples_numbers <- samples |>
  mutate(
    across(
      c(starts_with("sample_age"), starts_with("sample_gender")),
      \(x) suppressWarnings(as.numeric(as_text(x)))
    )
  )

# Find ages where the minimum is above the mean or the maximum, or the mean
# above the maximum
samples_numbers |>
  filter(
    sample_age_min > sample_age_max |
      sample_age_mean < sample_age_min |
      sample_age_mean > sample_age_max
  ) |>
  select(
    .row,
    paper,
    paper_label,
    sample,
    sample_age_mean,
    sample_age_min,
    sample_age_max
  )

# Find samples of minors that aren't typed "children", e.g. adolescents of
# 13-17 coded as "public"
samples_numbers |>
  filter(
    sample_age_max < 18 | sample_age_mean < 18,
    !str_detect(sample_type, "children")
  ) |>
  select(
    .row,
    paper,
    paper_label,
    sample,
    sample_type,
    sample_age_mean,
    sample_age_min,
    sample_age_max
  )

# Find "Unspecified" listed next to named countries. "Unspecified" is for
# samples whose country the paper doesn't give at all.
samples |>
  filter(
    str_detect(sample_country, "Unspecified"),
    sample_country != "Unspecified"
  ) |>
  select(.row, paper, paper_label, sample, sample_country)

# Find samples whose gender percentages add up to more than 100, or whose
# gender counts add up to more than sample_n. Rounding can add up to 1.
samples_numbers |>
  mutate(
    gender_pct = rowSums(
      pick(sample_gender_f_pct, sample_gender_m_pct, sample_gender_other_pct),
      na.rm = TRUE
    ),
    gender_n = rowSums(
      pick(sample_gender_f_n, sample_gender_m_n, sample_gender_other_n),
      na.rm = TRUE
    )
  ) |>
  filter(gender_pct > 101 | gender_n > sample_n + 1) |>
  select(
    .row,
    paper,
    paper_label,
    sample,
    sample_n,
    starts_with("sample_gender"),
    gender_pct,
    gender_n
  )

# Find gender counts and percentages that don't match, e.g. 59 men out of 319
# (18.5%) coded as 22.7% men. Rounding can add up to 1 percentage point.
samples_numbers |>
  select(
    .row,
    paper,
    paper_label,
    sample,
    sample_n,
    starts_with("sample_gender")
  ) |>
  pivot_longer(
    starts_with("sample_gender"),
    names_to = c("gender", ".value"),
    names_pattern = "sample_gender_(.+)_(n|pct)"
  ) |>
  mutate(pct_from_n = n / sample_n * 100) |>
  filter(abs(pct_from_n - pct) > 1)

# Validation: Statistics-level -------------------------------------------

# Find columns in the codebook but not in the sheet, and the other way around
statistics_columns <- tibble(column = setdiff(names(statistics), ".row")) |>
  mutate(position = row_number())
statistics_codebook_columns <- codebook_sheet_columns |>
  filter(sheet == "Statistics-level") |>
  select(column, position)

anti_join(statistics_codebook_columns, statistics_columns, by = "column")
anti_join(statistics_columns, statistics_codebook_columns, by = "column")

# Find columns that both have, but in a different order
inner_join(
  statistics_columns,
  statistics_codebook_columns,
  by = "column",
  suffix = c("_sheet", "_codebook")
) |>
  filter(rank(position_sheet) != rank(position_codebook))

check_formula_errors(statistics_sheet, statistics)
check_dates(statistics_sheet, statistics)
check_spaces(statistics_sheet, statistics, "Statistics-level")

# Find lookups that were typed over or point at the wrong row or column, e.g.
# a condition_label looked up by the sample number
check_lookup_formula(
  statistics,
  sheet_url,
  "Statistics-level",
  "paper_label",
  "=FILTER('Paper-level'!B:B, 'Paper-level'!A:A=A{row})"
)

check_lookup_formula(
  statistics,
  sheet_url,
  "Statistics-level",
  "outcome_label",
  "=FILTER('Outcome-level'!E:E, 'Outcome-level'!A:A=A{row},'Outcome-level'!C:C=C{row},'Outcome-level'!D:D=D{row},'Outcome-level'!G:G=F{row})"
)

check_lookup_formula(
  statistics,
  sheet_url,
  "Statistics-level",
  "time_1_label",
  "=FILTER('Outcome-level'!H:H, 'Outcome-level'!A:A=A{row},'Outcome-level'!C:C=C{row},'Outcome-level'!D:D=D{row},'Outcome-level'!G:G=F{row})"
)

check_lookup_formula(
  statistics,
  sheet_url,
  "Statistics-level",
  "time_2_label",
  "=IF(H{row}=\"-\",\"-\",FILTER('Outcome-level'!H:H, 'Outcome-level'!A:A=A{row},'Outcome-level'!C:C=C{row},'Outcome-level'!D:D=D{row},'Outcome-level'!G:G=H{row}))"
)

check_lookup_formula(
  statistics,
  sheet_url,
  "Statistics-level",
  "condition_label",
  "=FILTER('Condition-level'!F:F, 'Condition-level'!A:A=A{row},'Condition-level'!C:C=C{row},'Condition-level'!E:E=J{row})"
)

check_lookup_formula(
  statistics,
  sheet_url,
  "Statistics-level",
  "condition_category",
  "=FILTER('Condition-level'!G:G, 'Condition-level'!A:A=A{row},'Condition-level'!C:C=C{row},'Condition-level'!E:E=J{row})"
)

check_lookup_formula(
  statistics,
  sheet_url,
  "Statistics-level",
  "sample_label",
  "=FILTER('Sample-level'!E:E, 'Sample-level'!A:A=A{row},'Sample-level'!C:C=C{row},'Sample-level'!D:D=M{row})"
)

statistics_cells <- codebook_cells(statistics, "Statistics-level")
statistics_factors <- factor_levels(statistics_cells)

# Find required cells that are empty
statistics_cells |>
  filter(required, is.na(value)) |>
  select(.row, paper, column) |>
  print(n = Inf)

# Find values without statistic_from_paper, which says whether the value was
# reported, calculated, or estimated
statistics |>
  filter(!is.na(statistic_value), is.na(statistic_from_paper)) |>
  select(.row, paper, paper_label, statistics, statistic, statistic_name)

# Find number cells that aren't a number, aren't a whole number (for
# integers), or are outside the allowed range
statistics_cells |>
  filter(type %in% c("integer", "number"), !is.na(value), is.na(number)) |>
  select(.row, paper, column, value)

statistics_cells |>
  filter(type == "integer", number %% 1 != 0) |>
  select(.row, paper, column, value)

statistics_cells |>
  filter(number < min | number > max) |>
  select(.row, paper, column, value, min, max)

# Find levels that aren't in the codebook
statistics_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  count(column, level, sort = TRUE)

statistics_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  select(.row, paper, column, value)

check_duplicates(
  statistics,
  paper,
  statistics,
  statistic
)

# Find statistics groups used for more than one combination of study,
# outcome, time, condition, and sample, e.g. for two outcomes
statistics |>
  filter(!is.na(statistics)) |>
  distinct(
    paper,
    paper_label,
    statistics,
    study,
    outcome,
    time_1,
    time_2,
    condition,
    sample
  ) |>
  check_duplicates(paper, statistics)

# Find combinations of study, outcome, time, condition, and sample that have
# more than one statistics group, e.g. a second measure coded under the same
# outcome
statistics |>
  filter(!is.na(statistics)) |>
  distinct(
    paper,
    paper_label,
    study,
    outcome,
    time_1,
    time_2,
    condition,
    sample,
    statistics
  ) |>
  check_duplicates(paper, study, outcome, time_1, time_2, condition, sample)

# Find statistics that appear more than once in a statistics group, e.g. two
# n's
statistics |>
  filter(!is.na(statistic_name)) |>
  check_duplicates(paper, statistics, statistic_name) |>
  select(
    .row,
    paper,
    paper_label,
    statistics,
    statistic,
    statistic_name,
    statistic_value
  )

# Find statistics groups with the same values as a group of another paper,
# e.g. a paper's coding pasted under the wrong paper number, or two papers
# that report the same data. n is left out, since two codings of the same data
# can differ in it. A group needs at least two values, so that a lone
# percentage doesn't match by chance; rounded values such as M 4 and SD 1.4
# still can.
statistics |>
  filter(!is.na(statistic_value), statistic_name != "n") |>
  summarise(
    values = paste(
      sort(paste(statistic_name, statistic_value)),
      collapse = ", "
    ),
    count = n(),
    .by = c(paper, paper_label, statistics)
  ) |>
  filter(count >= 2) |>
  filter(n_distinct(paper) > 1, .by = values) |>
  arrange(values, paper) |>
  select(paper, paper_label, statistics, values)

# Find statistics groups with the same values as another group of the same
# paper, e.g. a baseline mean copied into the follow-up group. As above, n is
# left out and a group needs at least two values. Many hits aren't errors: two
# groups can have the same rounded mean or the same count.
statistics |>
  filter(!is.na(statistic_value), statistic_name != "n") |>
  summarise(
    values = paste(
      sort(paste(statistic_name, statistic_value)),
      collapse = ", "
    ),
    count = n(),
    .by = c(paper, paper_label, study, outcome, time_1, condition, statistics)
  ) |>
  filter(count >= 2) |>
  filter(n() > 1, .by = c(paper, values)) |>
  arrange(paper, values) |>
  select(
    paper,
    paper_label,
    study,
    outcome,
    time_1,
    condition,
    statistics,
    values
  )

# Find statistics whose study, condition, sample, or outcome and time isn't in
# the sheet for that level. Empty ones are reported by the codebook checks.
check_orphans(statistics, studies, by = c("paper", "study")) |>
  select(.row, paper, paper_label, study, statistics)

check_orphans(
  filter(statistics, !is.na(condition)),
  conditions,
  by = c("paper", "study", "condition")
) |>
  select(.row, paper, paper_label, study, statistics, condition)

check_orphans(
  filter(statistics, !is.na(sample)),
  samples,
  by = c("paper", "study", "sample")
) |>
  select(.row, paper, paper_label, study, statistics, sample)

check_orphans(
  filter(statistics, !is.na(outcome), !is.na(time_1)),
  outcomes,
  by = c("paper", "study", "outcome", "time_1" = "time")
) |>
  select(.row, paper, paper_label, study, statistics, outcome, time_1)

check_orphans(
  filter(statistics, !is.na(time_2)),
  outcomes,
  by = c("paper", "study", "outcome", "time_2" = "time")
) |>
  select(.row, paper, paper_label, study, statistics, outcome, time_2)

# Find samples of one condition used with another condition in a
# between-subjects study, e.g. the 2D video group's statistics linked to the
# control sample. The "(total)" samples cover all conditions, so they're left
# out. The labels come from Sample-level, since the lookups here can be wrong.
statistics |>
  filter(!is.na(condition), !is.na(sample)) |>
  distinct(paper, study, sample, condition) |>
  inner_join(
    filter(studies, study_design == "between") |>
      select(paper, paper_label, study),
    by = c("paper", "study")
  ) |>
  inner_join(
    filter(samples, !str_starts(sample_label, "\\(total\\)")) |>
      select(paper, study, sample, sample_label),
    by = c("paper", "study", "sample")
  ) |>
  filter(n() > 1, .by = c(paper, study, sample)) |>
  arrange(paper, study, sample, condition) |>
  select(paper, paper_label, study, sample, sample_label, condition)

# Find statistics groups whose n is larger than their sample's sample_n.
# sample_n counts participants, and n can count observations such as meals or
# sales, so many hits aren't errors.
statistics |>
  filter(statistic_name == "n") |>
  inner_join(
    select(samples, paper, study, sample, sample_n),
    by = c("paper", "study", "sample")
  ) |>
  filter(statistic_value > sample_n) |>
  select(
    .row,
    paper,
    paper_label,
    study,
    sample,
    sample_label,
    statistics,
    n = statistic_value,
    sample_n
  )

# Find change scores whose baseline (time_2) isn't before time_1
statistics |>
  filter(time_2 >= time_1) |>
  select(.row, paper, paper_label, statistics, outcome, time_1, time_2)

# Find papers whose statistics groups aren't numbered 1, 2, 3, ...
statistics |>
  distinct(paper, paper_label, statistics) |>
  filter(!is.na(statistics)) |>
  check_sequence(statistics, paper)

# Find statistics groups whose statistics aren't numbered 1, 2, 3, ...
check_sequence(statistics, statistic, paper, statistics) |>
  select(.row, paper, paper_label, statistics, statistic)

# Find percentages below 0 or above 100
statistics |>
  filter(
    statistic_name == "percentage",
    statistic_value < 0 | statistic_value > 100
  ) |>
  select(.row, paper, paper_label, statistics, statistic_value)

# Find means outside the outcome's scale, e.g. a mean of 9 on a 0-5 scale.
# The range is read from the first "number-number" or "number to number" in
# outcome_scale. Scales that Sheets stored as dates (read as e.g. 2026-01-07)
# give a minimum above the maximum and are left out; Outcome-level reports
# them. Change scores (with a time_2) can be negative, so they're left out too.
# A mean can also be a sum of items whose scale is described per item.
outcomes |>
  mutate(
    scale = as_text(outcome_scale),
    range = str_match(
      scale,
      "(-?\\d+(?:\\.\\d+)?)\\s*(?:-|–|to)\\s*(-?\\d+(?:\\.\\d+)?)"
    ),
    scale_min = as.numeric(range[, 2]),
    scale_max = as.numeric(range[, 3])
  ) |>
  filter(scale_min < scale_max) |>
  select(paper, study, outcome, time, scale, scale_min, scale_max) |>
  inner_join(
    filter(statistics, statistic_name == "M", is.na(time_2)),
    by = c("paper", "study", "outcome", "time" = "time_1")
  ) |>
  filter(statistic_value < scale_min | statistic_value > scale_max) |>
  select(
    .row,
    paper,
    paper_label,
    study,
    outcome,
    statistics,
    statistic_value,
    scale
  )

# Find counts from the paper (n, successes, failures) that aren't whole
# numbers. Calculated or estimated counts can have decimals, but then
# statistic_from_paper should be "no" or "approx.".
statistics |>
  filter(
    statistic_name %in% c("n", "successes", "failures"),
    statistic_from_paper == "yes",
    statistic_value %% 1 != 0
  ) |>
  select(.row, paper, paper_label, statistics, statistic_name, statistic_value)

# Find values from the paper with more than four decimals. Papers rarely
# report that many, so these are probably calculated (statistic_from_paper
# "no") or estimated ("approx.").
statistics |>
  filter(
    statistic_from_paper == "yes",
    abs(statistic_value * 1e4 - round(statistic_value * 1e4)) > 1e-6
  ) |>
  select(.row, paper, paper_label, statistics, statistic_name, statistic_value)

# Find statistics groups with a mean that lack n or an SD or SE, or with an
# SD or SE but no mean or regression coefficient (beta)
statistics |>
  filter(!is.na(statistic_name)) |>
  summarise(
    statistic_names = paste(sort(statistic_name), collapse = ", "),
    has_m = "M" %in% statistic_name,
    has_n = "n" %in% statistic_name,
    has_spread = any(c("SD", "SE") %in% statistic_name),
    has_beta = "beta" %in% statistic_name,
    .by = c(paper, paper_label, study, statistics)
  ) |>
  filter(has_m & (!has_n | !has_spread) | has_spread & !has_m & !has_beta) |>
  select(paper, paper_label, study, statistics, statistic_names)

# Find statistics groups with successes, failures, or a percentage that lack
# one of the four (successes, failures, n, percentage), or where they don't
# add up: successes + failures should be n, and successes / n the percentage.
# Rounding can add up to 0.5 to the count and 1 to the percentage, e.g. when
# successes were calculated from a reported percentage.
statistics |>
  filter(statistic_name %in% c("percentage", "successes", "failures", "n")) |>
  pivot_wider(
    id_cols = c(paper, paper_label, study, statistics),
    names_from = statistic_name,
    values_from = statistic_value,
    values_fn = \(x) if (length(x) == 1) x else NA_real_
  ) |>
  filter(!is.na(percentage) | !is.na(successes) | !is.na(failures)) |>
  filter(
    is.na(successes) |
      is.na(failures) |
      is.na(n) |
      is.na(percentage) |
      abs(successes + failures - n) > 0.5 |
      abs(successes / n * 100 - percentage) > 1
  )

# Find statistics groups with an estimated value (statistic_from_paper
# "approx.") but no note in the group that says how it was estimated
statistics |>
  filter(
    any(statistic_from_paper %in% "approx."),
    all(is.na(statistic_notes)),
    .by = c(paper, statistics)
  ) |>
  distinct(paper, paper_label, study, statistics)

# Find statistics groups where exactly one of successes, failures, and n is
# estimated. Any two of them give the third (successes + failures = n), so a
# value calculated from two reported ones is "no", and one calculated from an
# estimate is "approx." too: a group has none or at least two estimated
# counts. E.g. failures as n minus reported successes marked "approx.".
statistics |>
  filter(statistic_name %in% c("successes", "failures", "n")) |>
  summarise(
    from_paper = paste(statistic_name, statistic_from_paper, collapse = ", "),
    counts = n_distinct(statistic_name),
    estimated = sum(statistic_from_paper %in% "approx."),
    .by = c(paper, paper_label, study, statistics)
  ) |>
  filter(counts == 3, estimated == 1) |>
  select(paper, paper_label, study, statistics, from_paper)

# Validation: Effects-level ----------------------------------------------

# Find columns in the codebook but not in the sheet, and the other way around
effects_columns <- tibble(column = setdiff(names(effects), ".row")) |>
  mutate(position = row_number())
effects_codebook_columns <- codebook_sheet_columns |>
  filter(sheet == "Effects-level") |>
  select(column, position)

anti_join(effects_codebook_columns, effects_columns, by = "column")
anti_join(effects_columns, effects_codebook_columns, by = "column")

# Find columns that both have, but in a different order
inner_join(
  effects_columns,
  effects_codebook_columns,
  by = "column",
  suffix = c("_sheet", "_codebook")
) |>
  filter(rank(position_sheet) != rank(position_codebook))

check_formula_errors(effects_sheet, effects)
check_dates(effects_sheet, effects)
check_spaces(effects_sheet, effects, "Effects-level")

# Find lookups that were typed over or point at the wrong row, e.g. an
# effect_size_se typed as a value, which goes stale when the effect is
# recalculated. Study, outcome, and the intervention columns come from
# intervention_statistics_1 (column Q), the control columns from
# control_statistics_1 (S), and the times for difference-in-differences from
# the _2 groups (R and T).
check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "paper_label",
  "=FILTER('Paper-level'!B:B, 'Paper-level'!A:A=A{row})"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "study",
  "=UNIQUE(FILTER('Statistics-level'!C:C, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=Q{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "outcome",
  "=UNIQUE(FILTER('Statistics-level'!D:D, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=Q{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "outcome_label",
  "=UNIQUE(FILTER('Statistics-level'!E:E, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=Q{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "intervention_condition",
  "=UNIQUE(FILTER('Statistics-level'!J:J, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=Q{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "intervention_time_1",
  "=UNIQUE(FILTER('Statistics-level'!F:F, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=Q{row}))"
)

# The sheet's intervention_time_2 formula ends in a line break
check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "intervention_time_2",
  "=IF(R{row}=\"-\", \"-\", UNIQUE(FILTER('Statistics-level'!F:F, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=R{row})))\n"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "intervention_label",
  "=UNIQUE(FILTER('Statistics-level'!K:K, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=Q{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "intervention_sample",
  "=UNIQUE(FILTER('Statistics-level'!M:M, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=Q{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "control_condition",
  "=UNIQUE(FILTER('Statistics-level'!J:J, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=S{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "control_time_1",
  "=UNIQUE(FILTER('Statistics-level'!F:F, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=S{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "control_time_2",
  "=IF(T{row}=\"-\", \"-\", UNIQUE(FILTER('Statistics-level'!F:F, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=T{row})))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "control_label",
  "=UNIQUE(FILTER('Statistics-level'!K:K, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=S{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "control_sample",
  "=UNIQUE(FILTER('Statistics-level'!M:M, 'Statistics-level'!A:A=A{row}, 'Statistics-level'!O:O=S{row}))"
)

check_lookup_formula(
  effects,
  sheet_url,
  "Effects-level",
  "effect_size_se",
  "=IF(Z{row}=\"-\", \"-\", SQRT(Z{row}))"
)

effects_cells <- codebook_cells(effects, "Effects-level")
effects_factors <- factor_levels(effects_cells)

# Find required cells that are empty
effects_cells |>
  filter(required, is.na(value)) |>
  select(.row, paper, column)

# Find number cells that aren't a number, aren't a whole number (for
# integers), or are outside the allowed range
effects_cells |>
  filter(type %in% c("integer", "number"), !is.na(value), is.na(number)) |>
  select(.row, paper, column, value)

effects_cells |>
  filter(type == "integer", number %% 1 != 0) |>
  select(.row, paper, column, value)

effects_cells |>
  filter(number < min | number > max) |>
  select(.row, paper, column, value, min, max)

# Find levels that aren't in the codebook
effects_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  count(column, level, sort = TRUE)

effects_factors |>
  anti_join(codebook_levels, by = c("column", "level" = "value")) |>
  select(.row, paper, column, value)

check_duplicates(effects, paper, effect) |>
  select(.row, paper, paper_label, effect)

# Find papers whose effects aren't numbered 1, 2, 3, ...
effects |>
  distinct(paper, paper_label, effect) |>
  check_sequence(effect, paper)

# Find effects that refer to a statistics group that isn't in
# Statistics-level
effects |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    intervention_statistics_1,
    intervention_statistics_2,
    control_statistics_1,
    control_statistics_2
  ) |>
  pivot_longer(
    -c(.row, paper, paper_label, effect),
    names_to = "column",
    values_to = "statistics",
    values_drop_na = TRUE
  ) |>
  check_orphans(statistics, by = c("paper", "statistics"))

# Find effects whose study, outcome, conditions, times, or samples differ from
# those of their statistics groups (intervention_statistics_1 and
# control_statistics_1), e.g. because a lookup formula was typed over
statistics_groups <- statistics |>
  distinct(paper, statistics, study, outcome, time_1, condition, sample)

effects |>
  left_join(
    rename_with(statistics_groups, \(x) paste0(x, "_i"), -paper),
    by = c("paper", "intervention_statistics_1" = "statistics_i")
  ) |>
  left_join(
    rename_with(statistics_groups, \(x) paste0(x, "_c"), -paper),
    by = c("paper", "control_statistics_1" = "statistics_c")
  ) |>
  filter(
    study != study_i |
      study != study_c |
      outcome != outcome_i |
      outcome != outcome_c |
      intervention_condition != condition_i |
      intervention_time_1 != time_1_i |
      intervention_sample != sample_i |
      control_condition != condition_c |
      control_time_1 != time_1_c |
      control_sample != sample_c
  ) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    intervention_statistics_1,
    control_statistics_1,
    study,
    study_i,
    study_c,
    outcome,
    outcome_i,
    outcome_c,
    intervention_condition,
    condition_i,
    control_condition,
    condition_c,
    intervention_time_1,
    time_1_i,
    control_time_1,
    time_1_c,
    intervention_sample,
    sample_i,
    control_sample,
    sample_c
  )

# Find effects whose control is measured at another time than the
# intervention, while the control condition was also measured at the
# intervention's time, e.g. a second-wave intervention group compared with the
# control's first wave. Pre-post effects (the same condition on both sides) and
# difference-in-differences effects compare times on purpose, so they're left
# out.
effects |>
  filter(
    is.na(intervention_statistics_2),
    intervention_condition != control_condition,
    intervention_time_1 != control_time_1
  ) |>
  inner_join(
    select(
      statistics_groups,
      paper,
      study,
      outcome,
      condition,
      time_1,
      same_time_control = statistics
    ),
    by = c(
      "paper",
      "study",
      "outcome",
      "control_condition" = "condition",
      "intervention_time_1" = "time_1"
    )
  ) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    intervention_statistics_1,
    intervention_time_1,
    control_statistics_1,
    control_time_1,
    same_time_control
  )

# Find effects whose type doesn't match their statistics groups:
# difference-in-differences types need the _2 groups, and SMD, OR2DL, and
# SMCC are calculated without them, e.g. a difference-in-differences effect
# named "SMD", which the recalculation below would get wrong
effects |>
  filter(
    effect_size_name %in%
      c("SMD DiD", "OR2DL DiD") &
      (is.na(intervention_statistics_2) | is.na(control_statistics_2)) |
      effect_size_name %in%
        c("SMD", "OR2DL", "SMCC") &
        (!is.na(intervention_statistics_2) | !is.na(control_statistics_2))
  ) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    effect_size_name,
    intervention_statistics_2,
    control_statistics_2
  )

# Find comparisons with more than one effect that goes into the meta-analysis
# (e.g. a reported test and a recalculated effect, or an original d and a
# converted SMD, where only one should have effect_exclude "no")
effects |>
  filter(effect_exclude %in% "no") |>
  check_duplicates(
    paper,
    study,
    outcome,
    intervention_condition,
    intervention_time_1,
    intervention_time_2,
    intervention_sample,
    control_condition,
    control_time_1,
    control_time_2,
    control_sample
  )

# Find effects whose intervention and control use the same statistics group,
# except effects on one group's change scores (a group with a time_2), such
# as a one-sample SMCC or a reported pre-post d
change_score_groups <- statistics |>
  filter(!is.na(time_2)) |>
  distinct(paper, statistics)

effects |>
  filter(intervention_statistics_1 == control_statistics_1) |>
  anti_join(
    change_score_groups,
    by = c("paper", "intervention_statistics_1" = "statistics")
  ) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    effect_size_name,
    intervention_statistics_1,
    control_statistics_1
  )

# Find effects in the meta-analysis whose intervention side isn't an
# intervention condition
effects |>
  filter(effect_exclude == "no") |>
  check_orphans(
    filter(conditions, condition_category == "intervention"),
    by = c("paper", "study", "intervention_condition" = "condition")
  ) |>
  select(.row, paper, paper_label, effect, intervention_condition)

# Find effects in the meta-analysis of a between-subjects study whose control
# side is an intervention condition, e.g. a control coded as an intervention.
# Within-subjects and pre-post designs use the same condition on both sides.
effects |>
  filter(effect_exclude == "no") |>
  inner_join(
    conditions |>
      filter(
        condition_category == "intervention",
        study_design == "between"
      ) |>
      select(paper, study, condition, condition_label),
    by = c("paper", "study", "control_condition" = "condition")
  ) |>
  select(.row, paper, paper_label, effect, control_condition, condition_label)

# Find effects in the meta-analysis of a kind it doesn't use: only OR2DL,
# OR2DL DiD, SMCC, SMD, SMD DiD, and g are pooled
effects |>
  filter(
    effect_exclude == "no",
    !effect_size_name %in%
      c("OR2DL", "OR2DL DiD", "SMCC", "SMD", "SMD DiD", "g")
  ) |>
  select(.row, paper, paper_label, effect, effect_size_name)

# Find excluded effects without a note that says why
effects |>
  filter(effect_exclude == "yes", is.na(effect_notes)) |>
  select(.row, paper, paper_label, effect, effect_size_name)

# Find effect sizes outside their confidence interval, or intervals whose
# lower bound is above the upper bound
effects |>
  filter(
    effect_size < effect_size_lower |
      effect_size > effect_size_upper |
      effect_size_lower > effect_size_upper
  ) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    effect_size,
    effect_size_lower,
    effect_size_upper
  )

# Find effects that don't reproduce: effect sizes or variances that differ
# from a recalculation from the statistics with r/effect-functions.r. Effects
# it can't calculate, such as a reported d, are left out.
recalculated <- effects |>
  select(-.row) |>
  calculate_effects(statistics) |>
  select(
    paper,
    study,
    outcome,
    effect,
    effect_size_recalculated = effect_size,
    effect_size_var_recalculated = effect_size_var
  )

effects |>
  inner_join(recalculated, by = c("paper", "study", "outcome", "effect")) |>
  filter(
    abs(effect_size - effect_size_recalculated) > 0.001 |
      abs(effect_size_var - effect_size_var_recalculated) > 0.001
  ) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    effect_size_name,
    effect_size,
    effect_size_recalculated,
    effect_size_var,
    effect_size_var_recalculated
  )

# Find effects in the meta-analysis without an effect size or variance, e.g.
# drafted rows that were never calculated, or an effect that was emptied after
# one of its statistics changed. The recalculated columns show what
# r/effect-functions.r would fill in, when it can calculate the effect.
# Excluded and undecided effects can keep just the paper's reported test, so
# they're left out.
effects |>
  filter(
    effect_exclude %in% "no",
    is.na(effect_size) | is.na(effect_size_var)
  ) |>
  left_join(recalculated, by = c("paper", "study", "outcome", "effect")) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    effect_size_name,
    effect_size,
    effect_size_recalculated,
    effect_size_var,
    effect_size_var_recalculated
  )

# Find effects we calculated (effect_from_paper "no") that can't be
# recalculated, e.g. because a statistic is missing or appears twice in a group
effects |>
  filter(effect_from_paper == "no") |>
  inner_join(recalculated, by = c("paper", "study", "outcome", "effect")) |>
  filter(is.na(effect_size_recalculated)) |>
  select(
    .row,
    paper,
    paper_label,
    effect,
    effect_size_name,
    intervention_statistics_1,
    control_statistics_1
  )

check_effect_direction(effects, statistics, outcomes)

# Find effects that go into the meta-analysis without an n for the
# intervention or the control group
n_statistics <- statistics |>
  filter(statistic_name == "n") |>
  distinct(paper, statistics)

effects |>
  filter(effect_exclude == "no") |>
  check_orphans(
    n_statistics,
    by = c("paper", "intervention_statistics_1" = "statistics")
  ) |>
  select(.row, paper, paper_label, effect, intervention_statistics_1)

effects |>
  filter(effect_exclude == "no") |>
  check_orphans(
    n_statistics,
    by = c("paper", "control_statistics_1" = "statistics")
  ) |>
  select(.row, paper, paper_label, effect, control_statistics_1)

# Validation: Paper status -----------------------------------------------

# meta-analysis.r doesn't read paper_status: a paper is on the website when
# it has an effect with effect_exclude "no" of a kind it pools, with an effect
# size and a variance. The checks below make the status match that.

# Find included papers that aren't coded all the way down
check_status_missing_rows(papers, studies, "included")
check_status_missing_rows(papers, samples, "included")
check_status_missing_rows(papers, conditions, "included")
check_status_missing_rows(papers, outcomes, "included")
check_status_missing_rows(papers, statistics, "included")

# Find included papers without an effect the meta-analysis can use, which
# leaves them off the website, e.g. a paper with only a reported d
effects_pooled <- effects |>
  filter(
    effect_exclude %in% "no",
    effect_size_name %in%
      c("OR2DL", "OR2DL DiD", "SMCC", "SMD", "SMD DiD", "g"),
    !is.na(effect_size),
    !is.na(effect_size_var)
  )

check_status_missing_rows(papers, effects_pooled, "included")

# Find included papers whose effects are still undecided (effect_exclude
# "maybe")
check_status_unexpected_rows(
  effects,
  papers,
  "included",
  effect_exclude == "maybe"
)

# Find papers that aren't included but have effects in the meta-analysis,
# which puts them on the website, e.g. an excluded paper whose effects were
# never set to "yes". An excluded paper can keep "maybe" effects while it
# waits for the authors.
check_status_unexpected_rows(
  effects,
  papers,
  c("unscreened", "in progress", "excluded", NA),
  effect_exclude == "no"
)

# Find unscreened papers that already have coding: a paper is screened
# before it's coded
check_status_unexpected_rows(studies, papers, "unscreened")
check_status_unexpected_rows(samples, papers, "unscreened")
check_status_unexpected_rows(conditions, papers, "unscreened")
check_status_unexpected_rows(outcomes, papers, "unscreened")
check_status_unexpected_rows(statistics, papers, "unscreened")
check_status_unexpected_rows(effects, papers, "unscreened")

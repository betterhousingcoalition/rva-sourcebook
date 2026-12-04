# richmond_seniors.R ----
# What:   Richmond city (51760) senior population change, with a focus on
#         lower-income seniors: residents 65+ by detailed age, residents 65+ by
#         ratio of income to poverty level, households with a householder 65+
#         by poverty status, and median household income of householders 65+.
#         Companion to r/richmond_senior_burden.R (tenure and cost burden).
# Source: tidycensus ACS 5-year, survey years 2014 / 2019 / 2024 (2024 = 2020-2024).
# Tables: B01001 (sex by age), B17024 (age by ratio of income to poverty level),
#         B17017 (poverty status by household type by age of householder),
#         B19049 (median household income by age of householder).
#         Poverty thresholds are indexed to inflation, so poverty-ratio counts are
#         comparable across windows; nominal income bands are not, which is why
#         this script uses B17024 rather than B19037. B19049 medians get a CPI-U
#         real-dollar column (2024 dollars) from data/bls_wage.rds, as in
#         r/acs_demographics.R.
#         B17024's universe excludes people in institutions (e.g. nursing homes)
#         and college dorms, so its 65+ total is below B01001's.
# Geo:    Richmond city, VA only.
# Output: data/richmond_seniors.rds -- list(age, poverty_ratio, hh_poverty, median_income)
#         data-out/richmond_seniors_age.csv, _poverty_ratio.csv, _hh_poverty.csv,
#         _median_income.csv

## 1. Setup ----
library(tidyverse)
library(tidycensus)
library(janitor)
source("_common.R") # export_csv()

if (Sys.getenv("CENSUS_API_KEY") == "") {
  renviron_path <- file.path(Sys.getenv("USERPROFILE"), "Documents", ".Renviron")
  if (file.exists(renviron_path)) readRenviron(renviron_path)
}
message("CENSUS_API_KEY present: ", Sys.getenv("CENSUS_API_KEY") != "")

dir.create("data", showWarnings = FALSE, recursive = TRUE)

geo_id <- "51760"
years <- c(2014, 2019, 2024)

## 2. Pull helpers ----
# One table, Richmond city only, keeping the full "!!" label (tables here nest
# to different depths, so the label is matched by pattern, not by level).
pull_tbl <- function(table, yr) {
  labs <- load_variables(yr, "acs5") |>
    filter(str_starts(name, paste0(table, "_"))) |>
    select(variable = name, label)
  get_acs(
    geography = "county", state = "VA", county = "760",
    table = table, year = yr, survey = "acs5"
  ) |>
    clean_names() |>
    select(geoid, variable, estimate, moe) |>
    left_join(labs, by = "variable") |>
    mutate(year = yr, label = str_remove_all(label, "^Estimate!!|:"))
}
pull_years <- function(table) map(years, \(y) pull_tbl(table, y)) |> list_rbind()

# Sum estimates, combine MOEs in quadrature, add a 0-100 CV.
agg <- function(df, by) {
  df |>
    summarise(estimate = sum(estimate), moe = sqrt(sum(moe^2)), .by = all_of(by)) |>
    mutate(cv = if_else(estimate > 0, (moe / 1.645) / estimate * 100, NA_real_))
}

# Share of a total with the ACS proportion MOE (ratio formula as fallback).
add_share <- function(df, by) {
  df |>
    mutate(
      total = sum(estimate), total_moe = sqrt(sum(moe^2)),
      share = estimate / total,
      rad = moe^2 - share^2 * total_moe^2,
      share_moe = if_else(rad >= 0, sqrt(rad), sqrt(moe^2 + share^2 * total_moe^2)) / total,
      .by = all_of(by)
    ) |>
    select(-rad, -total_moe)
}

## 3. Residents 65+ by detailed age (B01001) ----
age <- pull_years("B01001") |>
  filter(str_detect(label, "(65|67|70|75|80|85) (and|to|years)")) |>
  mutate(
    age = case_when(
      str_detect(label, "65 and 66|67 to 69|70 to 74") ~ "65-74",
      str_detect(label, "75 to 79|80 to 84") ~ "75-84",
      str_detect(label, "85 years") ~ "85 and over"
    )
  ) |>
  filter(!is.na(age)) |>
  agg(c("year", "age"))

## 4. Residents 65+ by ratio of income to poverty level (B17024) ----
# Bands: below 100% of poverty, 100-199% ("near poor"), 200%+.
pov_by_age <- pull_years("B17024") |>
  filter(str_detect(label, "65 to 74 years|75 years and over"), str_count(label, "!!") == 2) |>
  mutate(
    age = if_else(str_detect(label, "65 to 74"), "65-74", "75 and over"),
    band = str_extract(label, "[^!]+$"),
    band = case_when(
      str_detect(band, "^Under \\.50|^\\.50 to \\.74|^\\.75 to \\.99") ~ "Below poverty",
      str_detect(band, "^1\\.") ~ "100-199% of poverty",
      .default = "200%+ of poverty"
    )
  ) |>
  agg(c("year", "age", "band"))
poverty_ratio <- bind_rows(
  pov_by_age,
  pov_by_age |> agg(c("year", "band")) |> mutate(age = "65 and over")
) |>
  add_share(c("year", "age"))

## 5. Households with a householder 65+ by poverty status (B17017) ----
b17017 <- pull_years("B17017")
hh_poverty <- b17017 |>
  filter(str_detect(label, "Householder 65 years and over$")) |>
  mutate(poverty = if_else(str_detect(label, "below poverty"), "Below poverty", "At or above poverty")) |>
  agg(c("year", "poverty")) |>
  add_share("year")

## 6. Median household income, householder 65+ (B19049) ----
cpi_by_year <- read_rds("data/bls_wage.rds")$annual |>
  filter(measure == "cpi", year %in% years) |>
  select(year, cpi = value)
stopifnot("CPI present for all years (run r/bls_wage.R)" = setequal(cpi_by_year$year, years))
cpi_latest <- cpi_by_year$cpi[cpi_by_year$year == max(years)]

median_income <- pull_years("B19049") |>
  filter(!is.na(label)) |>
  mutate(
    age = str_extract(label, "[^!]+$") |> str_trim(),
    age = if_else(age == "Total", "All households", str_remove(age, "^Householder ") |> str_remove(" years"))
  ) |>
  left_join(cpi_by_year, by = join_by(year)) |>
  mutate(
    estimate_real = estimate * cpi_latest / cpi,
    moe_real = moe * cpi_latest / cpi,
    dollar_year = max(years)
  ) |>
  select(year, age, estimate, moe, estimate_real, moe_real, dollar_year)

## 7. Write ----
out <- list(age = age, poverty_ratio = poverty_ratio, hh_poverty = hh_poverty,
            median_income = median_income)
write_rds(out, "data/richmond_seniors.rds")
export_csv(age, "richmond_seniors_age")
export_csv(poverty_ratio, "richmond_seniors_poverty_ratio")
export_csv(hh_poverty, "richmond_seniors_hh_poverty")
export_csv(median_income, "richmond_seniors_median_income")
message("Wrote data/richmond_seniors.rds + 4 data-out/richmond_seniors_*.csv")

## 8. Validation ----
# Same-vintage benchmarks:
#  - B01001 65+ total equals the "65 and over" population in acs_demographics.rds.
#  - B17017 universe total equals B25003 total households (acs_market.rds).
#  - B17024 65+ total is at or below B01001 65+ (it excludes institutions).
dem <- read_csv("data-out/acs_demographics.csv", show_col_types = FALSE) |>
  filter(geoid == geo_id, measure == "age_sex", str_detect(category, "65 and over")) |>
  summarise(b01001_pub = sum(estimate), .by = year)
mk <- read_rds("data/acs_market.rds")
hh_tot <- mk$tenure |> filter(geoid == geo_id, tenure == "Total") |> select(year, b25003 = estimate)

chk <- age |>
  summarise(b01001 = sum(estimate), .by = year) |>
  left_join(dem, by = join_by(year)) |>
  left_join(poverty_ratio |> filter(age == "65 and over") |> summarise(b17024 = sum(estimate), .by = year),
            by = join_by(year)) |>
  left_join(b17017 |> filter(label == "Total") |> select(year, b17017 = estimate), by = join_by(year)) |>
  left_join(hh_tot, by = join_by(year)) |>
  left_join(hh_poverty |> summarise(b17017_65 = sum(estimate), .by = year), by = join_by(year))
# B25007 householders 65+ (from r/richmond_senior_burden.R), if that has been run.
b25007_path <- "data/richmond_senior_burden.rds"
if (file.exists(b25007_path)) {
  chk <- chk |> left_join(
    read_rds(b25007_path)$hh_age |> filter(age != "Under 65") |>
      summarise(b25007_65 = sum(estimate), .by = year),
    by = join_by(year)
  )
}
print(chk)

stopifnot(
  "all three years present" = all(map_lgl(out, \(d) setequal(unique(d$year), years))),
  "three age groups each year" = all(count(age, year)$n == 3),
  "three poverty bands per age group" = all(count(poverty_ratio, year, age)$n == 3),
  "no NA estimates" = !anyNA(c(age$estimate, poverty_ratio$estimate, hh_poverty$estimate,
                                median_income$estimate)),
  "B01001 65+ matches acs_demographics (same vintage)" = all(chk$b01001 == chk$b01001_pub),
  "B17017 total matches B25003 households (same vintage)" = all(chk$b17017 == chk$b25003),
  "B17024 65+ at or below B01001 65+" = all(chk$b17024 <= chk$b01001),
  "B17017 householders 65+ match B25007 (same vintage)" =
    is.null(chk$b25007_65) || all(chk$b17017_65 == chk$b25007_65)
)

# Vintage-to-vintage changes: logged for the session log, never gated.
pct <- function(d, by) d |> arrange(year) |> mutate(pct_chg = estimate / lag(estimate) - 1, .by = all_of(by))
cat("\nResidents 65+ by age:\n");                 print(pct(age, "age"), n = Inf)
cat("\nResidents 65+ by poverty ratio:\n")
poverty_ratio |> select(year, age, band, estimate, moe, share, share_moe) |>
  pct(c("age", "band")) |> arrange(age, band, year) |> print(n = Inf)
cat("\nHouseholds, householder 65+, by poverty:\n"); print(pct(hh_poverty, "poverty"), n = Inf)
cat("\nMedian household income by householder age (real = 2024 $):\n"); print(median_income, n = Inf)
cat("richmond_seniors: validation passed\n")

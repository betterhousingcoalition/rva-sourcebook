# richmond_senior_burden.R ----
# What:   Richmond city (51760) householders 65 and over: households by tenure and
#         age of householder, and housing cost burden (30%+ of income) by age of
#         householder for renters and owners. Answers "how cost-burdened are
#         senior renters in the city?" -- the city counterpart to the Chesterfield
#         burden_age panel in r/chesterfield_context.R.
# Source: tidycensus ACS 5-year, survey years 2014 / 2019 / 2024 (2024 = 2020-2024).
# Tables: B25007 (tenure by age of householder), B25072 (age of householder by
#         gross rent as a percentage of household income), B25093 (age of
#         householder by selected monthly owner costs as a percentage of income).
#         B25072/B25093 top out at "35.0 percent or more", so severe burden (50%+)
#         by age is NOT available from these tables -- only 30%+.
# Geo:    Richmond city, VA only.
# Output: data/richmond_senior_burden.rds -- list(hh_age, burden_age)
#         data-out/richmond_hh_age.csv, data-out/richmond_burden_age.csv

## 1. Setup ----
library(tidyverse)
library(tidycensus)
library(janitor)
source("_common.R") # export_csv(), bhc

if (Sys.getenv("CENSUS_API_KEY") == "") {
  renviron_path <- file.path(Sys.getenv("USERPROFILE"), "Documents", ".Renviron")
  if (file.exists(renviron_path)) readRenviron(renviron_path)
}
message("CENSUS_API_KEY present: ", Sys.getenv("CENSUS_API_KEY") != "")

dir.create("data", showWarnings = FALSE, recursive = TRUE)

geo_id <- "51760"
years <- c(2014, 2019, 2024)

## 2. Pull helper ----
# One table, Richmond city only, with the label split on "!!" so each level of
# the table hierarchy is its own column (l1 = first level under "Total", etc.).
pull_tbl <- function(table, yr) {
  labs <- load_variables(yr, "acs5", cache = TRUE) |>
    filter(str_starts(name, paste0(table, "_"))) |>
    select(variable = name, label)
  get_acs(
    geography = "county", state = "VA", county = "760",
    table = table, year = yr, survey = "acs5", cache_table = TRUE
  ) |>
    clean_names() |>
    select(geoid, variable, estimate, moe) |>
    left_join(labs, by = "variable") |>
    mutate(
      year = yr,
      label = str_remove_all(label, "^Estimate!!|:$") |> str_remove_all(":")
    ) |>
    separate_wider_delim(label, "!!", names = c("total", "l1", "l2", "l3"),
                         too_few = "align_start", too_many = "drop")
}

# Sum estimates, combine MOEs in quadrature, add a 0-100 CV.
agg <- function(df, by) {
  df |>
    summarise(estimate = sum(estimate), moe = sqrt(sum(moe^2)), .by = all_of(by)) |>
    mutate(cv = if_else(estimate > 0, (moe / 1.645) / estimate * 100, NA_real_))
}

## 3. Householder age by tenure (B25007) ----
b25007 <- map(years, \(y) pull_tbl("B25007", y)) |> list_rbind()

hh_age <- b25007 |>
  filter(!is.na(l2)) |>
  mutate(
    tenure = str_remove(l1, " occupied"),
    age = case_when(
      str_detect(l2, "65 to 74") ~ "65-74",
      str_detect(l2, "75 to 84|85 years") ~ "75 and over",
      .default = "Under 65"
    )
  ) |>
  agg(c("year", "tenure", "age"))

## 4. Cost burden by age of householder (B25072 renters, B25093 owners) ----
# Burdened = lower bound of the income-share band is 30% or more. "Not computed"
# rows (no or negative income, no cash rent) are dropped from the denominator.
b25072 <- map(years, \(y) pull_tbl("B25072", y)) |> list_rbind() |> mutate(tenure = "Renter")
b25093 <- map(years, \(y) pull_tbl("B25093", y)) |> list_rbind() |> mutate(tenure = "Owner")

burden_age <- bind_rows(b25072, b25093) |>
  filter(!is.na(l2), !str_detect(l2, "(?i)not computed")) |>
  mutate(
    age = if_else(str_detect(l1, "65 years and over"), "65 and over", "Under 65"),
    lower = parse_number(l2),
    lower = if_else(str_detect(l2, "^Less than"), 0, lower),
    burdened = lower >= 30
  ) |>
  agg(c("year", "tenure", "age", "burdened"))

# Share burdened with a ratio-of-proportion MOE (falls back to the ratio formula
# when the proportion formula's radicand goes negative, per ACS handbook).
burden_share <- burden_age |>
  mutate(.b = if_else(burdened, "b", "nb")) |>
  select(year, tenure, age, .b, estimate, moe) |>
  pivot_wider(names_from = .b, values_from = c(estimate, moe)) |>
  mutate(
    total = estimate_b + estimate_nb,
    total_moe = sqrt(moe_b^2 + moe_nb^2),
    share = estimate_b / total,
    rad = moe_b^2 - share^2 * total_moe^2,
    share_moe = if_else(rad >= 0, sqrt(rad), sqrt(moe_b^2 + share^2 * total_moe^2)) / total
  ) |>
  select(year, tenure, age, burdened = estimate_b, total, share, share_moe)

## 5. Write ----
out <- list(hh_age = hh_age, burden_age = burden_age, burden_share = burden_share)
write_rds(out, "data/richmond_senior_burden.rds")
export_csv(hh_age, "richmond_hh_age")
export_csv(burden_share, "richmond_burden_age")
message("Wrote data/richmond_senior_burden.rds + data-out/richmond_hh_age.csv, richmond_burden_age.csv")

## 6. Validation ----
# Same-vintage benchmarks:
#  - B25007 totals by tenure equal B25003 tenure counts (acs_market.rds).
#  - B25072 universe total equals the B25070 renter total in acs_burden.rds
#    (same universe: renter-occupied units), including "Not computed".
mk <- read_rds("data/acs_market.rds")
ab <- read_rds("data/acs_burden.rds")

chk_tenure <- hh_age |>
  summarise(b25007 = sum(estimate), .by = c(year, tenure)) |>
  left_join(
    mk$tenure |> filter(geoid == geo_id, tenure %in% c("Owner", "Renter")) |>
      select(year, tenure, b25003 = estimate),
    by = join_by(year, tenure)
  )
chk_renter <- b25072 |>
  filter(is.na(l1)) |>
  select(year, b25072 = estimate) |>
  left_join(
    ab |> filter(geoid == geo_id, tenure == "Renter") |>
      summarise(b25070 = sum(estimate), .by = year),
    by = join_by(year)
  )
print(chk_tenure)
print(chk_renter)

stopifnot(
  "all three years present" = setequal(unique(hh_age$year), years) &&
    setequal(unique(burden_share$year), years),
  "no NA estimates" = !anyNA(c(hh_age$estimate, burden_age$estimate, burden_share$share)),
  "B25007 tenure totals match B25003 (same vintage)" = all(chk_tenure$b25007 == chk_tenure$b25003),
  "B25072 renter total matches B25070 (same vintage)" = all(chk_renter$b25072 == chk_renter$b25070)
)

# Vintage-to-vintage changes are logged for the session log, never gated.
cat("\nSenior (65+) households by tenure:\n")
hh_age |>
  mutate(age = if_else(age == "Under 65", age, "65 and over")) |>
  summarise(estimate = sum(estimate), .by = c(year, tenure, age)) |>
  filter(age == "65 and over") |>
  arrange(tenure, year) |>
  mutate(pct_chg_vs_prior = estimate / lag(estimate) - 1, .by = tenure) |>
  print()

cat("\nShare cost-burdened (30%+) by age of householder:\n")
burden_share |>
  mutate(share = round(share * 100, 1), share_moe = round(share_moe * 100, 1)) |>
  arrange(tenure, age, year) |>
  print(n = Inf)

cat("richmond_senior_burden: validation passed\n")

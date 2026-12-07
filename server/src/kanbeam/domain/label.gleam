import gleam/string

/// Board names, column names and task titles share whitespace normalization.
pub fn clean(value: String) -> Result(String, Nil) {
  case string.trim(value) {
    "" -> Error(Nil)
    trimmed -> Ok(trimmed)
  }
}

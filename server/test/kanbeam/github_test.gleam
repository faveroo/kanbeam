import gleam/dynamic/decode
import gleam/json
import gleeunit/should
import kanbeam/github_webhook

@external(erlang, "kanbeam_github", "issue")
fn issue(raw: String, minimum: Int) -> Result(String, Int)

@external(erlang, "kanbeam_github", "confirm_issue")
fn confirm_issue(
  public: String,
  written: String,
  id: Int,
) -> Result(String, Int)

@external(erlang, "kanbeam_github", "push_changes")
fn changes(
  context: String,
  issue: String,
) -> Result(#(String, String, List(#(String, String))), Nil)

pub fn webhook_signature_matches_the_original_bytes_test() {
  let secret = "It's a Secret to Everybody"
  let signature =
    "sha256=757107ea0eb2509fc211221cce984b8a37570b6d7586c22c46f4379c8b043e17"
  github_webhook.signature(secret, <<"Hello, World!">>, signature)
  |> should.be_true
  github_webhook.signature(secret, <<"Hello, World! ">>, signature)
  |> should.be_false
  github_webhook.signature(secret, <<"Hello, World!">>, "sha256=ff")
  |> should.be_false
}

pub fn github_pull_requests_are_excluded_test() {
  issue(
    "{\"id\":1,\"number\":2,\"title\":\"Pull request\",\"state\":\"open\",\"created_at\":\"2024-01-01\",\"updated_at\":\"2024-01-01\",\"pull_request\":{}}",
    0,
  )
  |> should.be_error
}

pub fn closed_webhook_waits_for_the_api_to_show_the_new_issue_version_test() {
  let assert Ok(#(_, _, _, _, _, metadata)) =
    github_webhook.event("issues", <<
      "{\"action\":\"closed\",\"installation\":{\"id\":1},\"repository\":{\"id\":2},\"issue\":{\"id\":3,\"number\":4,\"updated_at\":\"2024-01-01T00:00:01Z\"}}",
    >>)
  let assert Ok(minimum) =
    json.parse(metadata, decode.at(["issue_updated_at"], decode.int))
  let stored_issue =
    "{\"id\":3,\"number\":4,\"title\":\"Issue\",\"created_at\":\"2024-01-01T00:00:00Z\","
  issue(
    stored_issue
      <> "\"state\":\"open\",\"updated_at\":\"2024-01-01T00:00:00Z\"}",
    minimum,
  )
  |> should.equal(Error(425))
  issue(
    stored_issue
      <> "\"state\":\"closed\",\"updated_at\":\"2024-01-01T00:00:01Z\"}",
    minimum,
  )
  |> should.be_ok
  issue(
    stored_issue
      <> "\"state\":\"open\",\"updated_at\":\"2024-01-01T00:00:02Z\"}",
    minimum,
  )
  |> should.be_ok
}

pub fn github_remote_edit_wins_and_equal_changes_do_not_loop_test() {
  let context =
    "{\"desired\":{\"title\":\"Local\"},\"baseline\":{\"title\":\"Original\"},\"labels\":[]}"
  changes(context, "{\"title\":\"GitHub\",\"labels\":[]}")
  |> should.equal(Ok(#("conflict", "", [])))
  changes(context, "{\"title\":\"Local\",\"labels\":[]}")
  |> should.equal(Ok(#("same", "", [])))
  changes(context, "{\"title\":\"Original\",\"labels\":[]}")
  |> should.equal(Ok(#("push", "{\"title\":\"Local\"}", [])))
}

pub fn github_merges_independent_label_additions_and_removals_test() {
  let context =
    "{\"desired\":{\"labels\":[\"Accessibility\"]},\"baseline\":{\"labels\":[\"accessibility\",\"bug\"]},\"labels\":[]}"
  changes(
    context,
    "{\"labels\":[{\"name\":\"bug\"},{\"name\":\"documentation\"}]}",
  )
  |> should.equal(Ok(#("push", "{\"labels\":[\"documentation\"]}", [])))

  let context =
    "{\"desired\":{\"title\":\"Original\",\"labels\":[\"bug\",\"docs\"]},\"baseline\":{\"title\":\"Original\",\"labels\":[\"bug\"]},\"labels\":[]}"
  changes(context, "{\"title\":\"GitHub\",\"labels\":[{\"name\":\"bug\"}]}")
  |> should.equal(Ok(#("merge", "{\"labels\":[\"bug\",\"docs\"]}", [])))
}

pub fn github_label_write_waits_for_the_public_response_even_in_the_same_second_test() {
  let body =
    "{\"id\":3,\"number\":1,\"title\":\"Issue\",\"state\":\"open\",\"created_at\":\"2024-01-01T00:00:00Z\",\"updated_at\":\"2024-01-01T00:00:01Z\","
  let written =
    body <> "\"labels\":[{\"id\":99,\"name\":\"bug\",\"color\":\"ff0000\"}]}"
  confirm_issue(body <> "\"labels\":[]}", written, 3)
  |> should.equal(Error(425))
  confirm_issue(written, written, 3) |> should.be_ok
}

import gleeunit/should
import kanbeam/github_webhook

@external(erlang, "kanbeam_github", "issue")
fn issue(raw: String) -> Result(String, Nil)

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
  )
  |> should.be_error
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

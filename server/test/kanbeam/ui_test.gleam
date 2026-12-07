import gleam/option
import gleam/string
import gleeunit/should
import kanbeam/auth
import kanbeam/ui/snapshot
import kanbeam/ui/workspace

pub fn viewer_sees_escaped_card_text_without_column_mutations_test() {
  let user = auth.User("user", "Ana", "ana@example.test")
  let card =
    snapshot.Card("card", "Revisar <rascunho>", "Texto privado", "high", "")
  let lane = snapshot.Lane("lane", "Revisão", [card])
  let board = snapshot.Board("board", "Entrega", 4, "viewer", [lane], [], [])
  let html = workspace.page(user, [], option.Some(board))
  string.contains(html, "Revisar &lt;rascunho&gt;") |> should.be_true
  string.contains(html, "data-open=\"new-lane\"") |> should.be_false
}

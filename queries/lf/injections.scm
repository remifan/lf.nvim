; Code blocks {= ... =} are injected with the target language, resolved by the
; `lf-target-language!` directive (lua/lf/treesitter.lua) from the file's
; `target` declaration, `vim.b.lf_target_language`, or `syntax.target_language`.
; The {= and =} delimiters are excluded from the injected range.
((code_block) @injection.content
  (#lf-target-language! @injection.content)
  (#offset! @injection.content 0 2 0 -2))

([
  (line_comment)
  (block_comment)
] @injection.content
  (#set! injection.language "comment"))

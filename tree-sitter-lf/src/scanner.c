/**
 * External scanner for tree-sitter-lf
 *
 * Handles code blocks ({= ... =}) which can contain arbitrary target language code.
 * The content between {= and =} should be captured as a single token without
 * trying to parse it as LF syntax.
 */

#include "tree_sitter/parser.h"
#include <string.h>

enum TokenType {
  CODE_BODY,
};

void *tree_sitter_lf_external_scanner_create(void) { return NULL; }

void tree_sitter_lf_external_scanner_destroy(void *payload) {}

unsigned tree_sitter_lf_external_scanner_serialize(void *payload, char *buffer) {
  return 0;
}

void tree_sitter_lf_external_scanner_deserialize(void *payload, const char *buffer,
                                                  unsigned length) {}

static void advance(TSLexer *lexer) { lexer->advance(lexer, false); }

static void skip(TSLexer *lexer) { lexer->advance(lexer, true); }

/**
 * Scan for code body content between {= and =}
 *
 * This scanner is called after {= has been matched. Like the upstream Xtext
 * lexer, it takes everything up to the first =}, so a body may end in any
 * character ({= x++=}, {= int*=}, a comment just before =}). An empty body is left
 * to the grammar (the body is optional); an unterminated one runs to the end
 * of the input.
 */
bool tree_sitter_lf_external_scanner_scan(void *payload, TSLexer *lexer,
                                           const bool *valid_symbols) {
  if (!valid_symbols[CODE_BODY]) {
    return false;
  }

  bool has_content = false;
  lexer->result_symbol = CODE_BODY;

  while (true) {
    if (lexer->eof(lexer)) {
      // Unterminated code block (e.g. while typing): the body is everything.
      lexer->mark_end(lexer);
      return has_content;
    }

    if (lexer->lookahead == '=') {
      // The body ends before this = if a } follows.
      lexer->mark_end(lexer);
      advance(lexer);
      if (lexer->lookahead == '}') {
        return has_content;
      }
      has_content = true;
      continue;
    }

    advance(lexer);
    has_content = true;
  }
}

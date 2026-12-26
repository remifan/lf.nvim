package org.lflang.diagram.lsp;

import com.google.inject.Singleton;
import org.eclipse.emf.ecore.EClass;
import org.eclipse.lsp4j.SymbolKind;
import org.eclipse.xtext.ide.server.symbol.DocumentSymbolMapper.DocumentSymbolKindProvider;
import org.eclipse.xtext.ide.server.symbol.DocumentSymbolService;
import org.lflang.lf.LfPackage;

/**
 * The kinds of Lingua Franca's symbols (reactor: class, input: interface, ...) in the document and
 * workspace symbol lists. Upstream leaves Xtext's default: every symbol is a "property".
 */
class LFSymbolKinds {

  static SymbolKind of(EClass type) {
    if (type == null || type.getEPackage() != LfPackage.eINSTANCE) {
      return SymbolKind.Property;
    }
    return switch (type.getClassifierID()) {
      case LfPackage.REACTOR, LfPackage.IMPORTED_REACTOR -> SymbolKind.Class;
      case LfPackage.INSTANTIATION -> SymbolKind.Object;
      case LfPackage.INPUT, LfPackage.OUTPUT -> SymbolKind.Interface;
      case LfPackage.TIMER, LfPackage.ACTION, LfPackage.WATCHDOG -> SymbolKind.Event;
      case LfPackage.STATE_VAR -> SymbolKind.Field;
      case LfPackage.PARAMETER, LfPackage.METHOD_ARGUMENT -> SymbolKind.Variable;
      case LfPackage.METHOD -> SymbolKind.Method;
      case LfPackage.REACTION -> SymbolKind.Function; // (one with a name)
      case LfPackage.MODE -> SymbolKind.Enum;
      case LfPackage.TARGET_DECL -> SymbolKind.Module;
      default -> SymbolKind.Property; // (target settings, ...)
    };
  }

  /** For textDocument/documentSymbol. */
  static class InDocument extends DocumentSymbolKindProvider {
    @Override
    protected SymbolKind getSymbolKind(EClass type) {
      return of(type);
    }
  }

  /** For workspace/symbol. */
  @Singleton
  static class InWorkspace extends DocumentSymbolService {
    @Override
    protected SymbolKind getSymbolKind(EClass type) {
      return of(type);
    }
  }
}

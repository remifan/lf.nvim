package org.lflang.diagram.lsp;

import com.google.inject.Guice;
import com.google.inject.Injector;
import java.util.concurrent.CompletableFuture;
import org.eclipse.xtext.ide.server.symbol.DocumentSymbolMapper.DocumentSymbolKindProvider;
import org.eclipse.xtext.ide.server.symbol.DocumentSymbolService;
import org.eclipse.xtext.service.AbstractGenericModule;
import org.eclipse.xtext.util.Modules2;
import org.lflang.LFRuntimeModule;
import org.lflang.ide.LFIdeModule;
import org.lflang.ide.LFIdeSetup;

/**
 * Upstream's language setup, with the kinds of symbols (LFSymbolKinds). Xtext keeps one setup per
 * language, the last one registered.
 */
class LFServerSetup extends LFIdeSetup {

  static void doRegister() {
    // Loading upstream's extension registers a setup of its own: let it do so first.
    try {
      Class.forName(LFLanguageServerExtension.class.getName());
    } catch (ClassNotFoundException e) {
      throw new IllegalStateException(e);
    }
    injector = new LFServerSetup().createInjectorAndDoEMFRegistration();
  }

  @Override
  public Injector createInjector() {
    return Guice.createInjector(
        Modules2.mixin(
            new LFRuntimeModule(),
            new LFIdeModule(),
            new AbstractGenericModule() {
              public Class<? extends DocumentSymbolKindProvider> bindDocumentSymbolKindProvider() {
                return LFSymbolKinds.InDocument.class;
              }

              public Class<? extends DocumentSymbolService> bindDocumentSymbolService() {
                return LFSymbolKinds.InWorkspace.class;
              }
            }));
  }

  /**
   * Upstream's extension. The build of a federated program registers a setup without editor
   * services (FedGenerator.compileFederates), and completion and rename stop working: once a build
   * is done, the server's setup is registered again.
   */
  static class Extension extends LFLanguageServerExtension {
    // (upstream's annotations on these methods hold for the overrides)
    @Override
    public CompletableFuture<String> build(BuildArgs args) {
      return super.build(args).whenComplete((r, e) -> restore());
    }

    @Override
    public CompletableFuture<String[]> buildAndRun(BuildArgs args) {
      return super.buildAndRun(args).whenComplete((r, e) -> restore());
    }

    private static void restore() {
      new LFServerSetup().register(LFServerSetup.injector);
    }
  }
}

package org.lflang.diagram.lsp;

import com.google.inject.Injector;
import com.google.inject.Module;
import com.google.inject.name.Names;
import com.google.inject.util.Modules;
import de.cau.cs.kieler.kgraph.text.services.KGraphGrammarAccess;
import de.cau.cs.kieler.klighd.lsp.KGraphLanguageClient;
import de.cau.cs.kieler.klighd.lsp.interactive.layered.LayeredInteractiveLanguageServerExtension;
import de.cau.cs.kieler.klighd.lsp.interactive.rectpacking.RectpackingInteractiveLanguageServerExtension;
import de.cau.cs.kieler.klighd.lsp.launch.AbstractLanguageServer;
import de.cau.cs.kieler.klighd.lsp.launch.AbstractLsCreator;
import de.cau.cs.kieler.klighd.lsp.launch.AbstractRegistrationLanguageServerExtension;
import de.cau.cs.kieler.klighd.lsp.launch.ILanguageRegistration;
import de.cau.cs.kieler.klighd.lsp.launch.Language;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.function.Function;
import org.eclipse.lsp4j.jsonrpc.MessageConsumer;
import org.eclipse.xtext.Constants;
import org.eclipse.xtext.IGrammarAccess;
import org.eclipse.xtext.ide.server.ILanguageServerExtension;
import org.eclipse.xtext.ide.server.LanguageServerImpl;
import org.eclipse.xtext.service.AbstractGenericModule;
import org.eclipse.xtext.util.Modules2;
import org.lflang.generator.LanguageServerMessageReporter;

/**
 * The Lingua Franca language and diagram server (upstream's LanguageDiagramServer), with one more
 * extension: diagrams drawn as PNG images for Neovim (see NvimRenderExtension); and with
 * the kinds of symbols (see LFSymbolKinds, LFServerSetup).
 */
public class NvimDiagramServer extends AbstractLanguageServer {

  private static class Creator extends AbstractLsCreator {
    @Override
    public Module createLSModules(boolean socket) {
      return Modules2.mixin(
          Modules.override(super.createLSModules(socket))
              .with(
                  new AbstractGenericModule() {
                    public Class<? extends LanguageServerImpl> bindLanguageServerImpl() {
                      return LFLanguageServer.class;
                    }
                  }),
          it -> {
            // (upstream: a fix for https://github.com/kieler/KLighD/issues/144)
            it.bind(IGrammarAccess.class).to(KGraphGrammarAccess.class);
            it.bind(String.class)
                .annotatedWith(Names.named(Constants.LANGUAGE_NAME))
                .toInstance("de.cau.cs.kieler.kgraph.text.KGraph");
          });
    }

    LayeredInteractiveLanguageServerExtension constraints;
    RectpackingInteractiveLanguageServerExtension rectPack;
    LFLanguageServerExtension lfExtension;
    NvimRenderExtension render;

    @Override
    public void buildAndStartLS(
        Injector injector,
        LanguageServerImpl ls,
        InputStream in,
        OutputStream out,
        ExecutorService executor,
        Function<MessageConsumer, MessageConsumer> wrapper,
        boolean socket) {
      NvimRenderExtension.server = ls;
      NvimRenderExtension.serverInjector = injector;
      super.buildAndStartLS(injector, ls, in, out, executor, wrapper, socket);
    }

    @Override
    public List<ILanguageServerExtension> getLanguageServerExtensions() {
      constraints = injector.getInstance(LayeredInteractiveLanguageServerExtension.class);
      rectPack = injector.getInstance(RectpackingInteractiveLanguageServerExtension.class);
      lfExtension = injector.getInstance(LFServerSetup.Extension.class);
      render = new NvimRenderExtension();
      return List.of(
          injector.getInstance(Registration.class), constraints, rectPack, lfExtension, render);
    }

    @Override
    public Class<? extends KGraphLanguageClient> getRemoteInterface() {
      return LFLanguageClient.class;
    }

    @Override
    public void onConnect() {
      super.onConnect();
      constraints.setClient((KGraphLanguageClient) languageClient);
      rectPack.setClient((LFLanguageClient) languageClient);
      LanguageServerMessageReporter.setClient(languageClient);
      lfExtension.setClient((LFLanguageClient) languageClient);
      System.setOut(System.err);
    }
  }

  private static class LanguageRegistration implements ILanguageRegistration {
    @Override
    public void bindAndRegisterLanguages() {
      LFServerSetup.doRegister();
    }
  }

  static class Registration extends AbstractRegistrationLanguageServerExtension {
    @Override
    public List<Language> getLanguageExtensions() {
      return List.of(
          new Language("lf", "Lingua Franca", List.of()),
          new Language("ulf", "Lingua Franca", List.of()));
    }
  }

  public static void main(String[] args) {
    // Pictures are drawn offscreen: no display (on macOS, no Dock icon).
    System.setProperty("java.awt.headless", "true");
    new NvimDiagramServer().configureAndRun(new LanguageRegistration(), new Creator());
  }
}

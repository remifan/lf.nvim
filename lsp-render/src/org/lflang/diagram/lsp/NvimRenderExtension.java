package org.lflang.diagram.lsp;

import de.cau.cs.kieler.klighd.DiagramExportConfig;
import de.cau.cs.kieler.klighd.IExportBranding;
import de.cau.cs.kieler.klighd.LightDiagramServices;
import de.cau.cs.kieler.klighd.ViewContext;
import de.cau.cs.kieler.klighd.internal.util.KlighdInternalProperties;
import de.cau.cs.kieler.klighd.piccolo.IKlighdNode;
import de.cau.cs.kieler.klighd.piccolo.export.AbstractOffscreenRenderer;
import de.cau.cs.kieler.klighd.piccolo.export.KlighdAbstractSVGGraphics;
import de.cau.cs.kieler.klighd.piccolo.internal.nodes.KlighdMainCamera;
import com.google.inject.Injector;
import edu.umd.cs.piccolo.PRoot;
import edu.umd.cs.piccolo.util.PBounds;
import java.awt.Color;
import java.awt.Dimension;
import java.awt.Font;
import java.awt.Graphics2D;
import java.awt.Rectangle;
import java.awt.RenderingHints;
import java.awt.geom.AffineTransform;
import java.awt.geom.Point2D;
import java.awt.image.BufferedImage;
import java.io.ByteArrayOutputStream;
import java.io.OutputStream;
import java.lang.reflect.Method;
import java.util.Base64;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import javax.imageio.ImageIO;
import org.eclipse.core.runtime.IStatus;
import org.eclipse.core.runtime.Status;
import org.eclipse.elk.graph.properties.IPropertyHolder;
import org.eclipse.elk.graph.properties.MapPropertyHolder;
import org.eclipse.emf.ecore.EObject;
import org.eclipse.lsp4j.Position;
import org.eclipse.lsp4j.Range;
import org.eclipse.lsp4j.jsonrpc.services.JsonRequest;
import org.eclipse.swt.graphics.FontData;
import org.eclipse.xtext.ide.server.ILanguageServerAccess;
import org.eclipse.xtext.ide.server.ILanguageServerExtension;
import org.eclipse.xtext.ide.server.LanguageServerImpl;
import org.eclipse.xtext.ide.server.UriExtensions;
import org.eclipse.xtext.ide.server.WorkspaceManager;
import org.eclipse.xtext.nodemodel.ICompositeNode;
import org.eclipse.xtext.nodemodel.util.NodeModelUtils;

/**
 * Diagrams drawn by the language server as PNG images, for editors that show pictures but have no
 * browser (lf.nvim in kitty or Ghostty). KLighD lays the diagram out and builds its figures as for
 * an SVG export; here they are painted onto an image instead.
 *
 * <ul>
 *   <li>{@code lfnvim/version}: the version of these requests (an editor checks for them).
 *   <li>{@code lfnvim/render}: the diagram of a document as a PNG of a given size, fitted to it or
 *       at a given zoom and centre.
 *   <li>{@code lfnvim/locate}: the source of what is at a point of the last image of a document.
 * </ul>
 */
public class NvimRenderExtension implements ILanguageServerExtension {
  /** Changes when the requests change incompatibly. */
  public static final int VERSION = 1;

  /** Fitting never zooms in further than this. */
  private static final double MAX_FIT_ZOOM = 2.0;

  /** Margin, in pixels, of a fitted diagram. */
  private static final int FIT_MARGIN = 10;

  static LanguageServerImpl server;
  static Injector serverInjector;

  public static class RenderParams {
    public String uri;
    public int width;
    public int height;
    /** Pixels per diagram unit; null (or not positive): fit the diagram to the image. */
    public Double zoom;
    /** The diagram point at the centre of the image (with zoom). */
    public Double cx;

    public Double cy;
  }

  public static class RenderResult {
    /** The image, base64. */
    public String png;

    public int width;
    public int height;
    public double zoom;
    public double cx;
    public double cy;
    /** Server time, milliseconds. */
    public long ms;

    public String error;
  }

  public static class LocateParams {
    public String uri;
    /** Pixel of the last image of the document. */
    public double x;

    public double y;
  }

  public static class LocateResult {
    public String uri;
    public Range range;
    /** What was found (e.g. Reactor, Instantiation, Connection). */
    public String kind;
  }

  /** What the last image of a document shows, to find what is at a point of it. */
  private static class Shown {
    ViewContext viewContext;
    KlighdMainCamera camera;
    AffineTransform toImage;
  }

  private final Map<String, Shown> shown = new ConcurrentHashMap<>();

  @Override
  public void initialize(ILanguageServerAccess access) {}

  @JsonRequest("lfnvim/version")
  public CompletableFuture<Integer> version() {
    return CompletableFuture.completedFuture(VERSION);
  }

  private static WorkspaceManager workspace() throws ReflectiveOperationException {
    Method m = LanguageServerImpl.class.getDeclaredMethod("getWorkspaceManager");
    m.setAccessible(true);
    return (WorkspaceManager) m.invoke(server);
  }

  @JsonRequest("lfnvim/render")
  public CompletableFuture<RenderResult> render(RenderParams p) {
    // (a read request: it sees the document with every change sent before it)
    return server
        .getRequestManager()
        .runRead(
            cancel -> {
              long t0 = System.nanoTime();
              RenderResult r = new RenderResult();
              try {
                if (p.width < 1 || p.height < 1 || (long) p.width * p.height > 64_000_000L) {
                  throw new IllegalArgumentException("bad size " + p.width + "x" + p.height);
                }
                var uri = serverInjector.getInstance(UriExtensions.class).toUri(p.uri);
                workspace()
                    .doRead(
                        uri,
                        (doc, resource) -> {
                          try {
                            if (resource == null || resource.getContents().isEmpty()) {
                              r.error = "no model for " + p.uri;
                            } else {
                              draw(p, resource.getContents().get(0), r);
                            }
                          } catch (Throwable e) {
                            r.error = e.toString();
                          }
                          return null;
                        });
              } catch (Throwable e) {
                r.error = e.toString();
              }
              r.ms = (System.nanoTime() - t0) / 1_000_000;
              return r;
            });
  }

  private void draw(RenderParams p, Object model, RenderResult r) throws Exception {
    ViewContext vc = LightDiagramServices.translateModel2(model, null);
    if (vc == null) {
      r.error = "no diagram for " + p.uri;
      return;
    }
    Painter painter = new Painter();
    KlighdMainCamera camera = new KlighdMainCamera(new PRoot());
    painter.build(vc, camera);
    PBounds bounds = painter.bounds(camera);

    double zoom, cx, cy;
    if (p.zoom == null || !(p.zoom > 0) || p.cx == null || p.cy == null) {
      zoom =
          Math.min(
              MAX_FIT_ZOOM,
              Math.min(
                  (p.width - 2.0 * FIT_MARGIN) / Math.max(1, bounds.width),
                  (p.height - 2.0 * FIT_MARGIN) / Math.max(1, bounds.height)));
      zoom = Math.max(zoom, 0.01);
      cx = bounds.getCenterX();
      cy = bounds.getCenterY();
    } else {
      zoom = p.zoom;
      cx = p.cx;
      cy = p.cy;
    }
    AffineTransform toImage = new AffineTransform();
    toImage.translate(p.width / 2.0, p.height / 2.0);
    toImage.scale(zoom, zoom);
    toImage.translate(-cx, -cy);

    BufferedImage image = new BufferedImage(p.width, p.height, BufferedImage.TYPE_INT_RGB);
    Graphics2D g = image.createGraphics();
    g.setRenderingHint(RenderingHints.KEY_ANTIALIASING, RenderingHints.VALUE_ANTIALIAS_ON);
    g.setRenderingHint(
        RenderingHints.KEY_TEXT_ANTIALIASING, RenderingHints.VALUE_TEXT_ANTIALIAS_ON);
    g.setRenderingHint(RenderingHints.KEY_RENDERING, RenderingHints.VALUE_RENDER_QUALITY);
    g.setRenderingHint(RenderingHints.KEY_STROKE_CONTROL, RenderingHints.VALUE_STROKE_PURE);
    g.setRenderingHint(
        RenderingHints.KEY_FRACTIONALMETRICS, RenderingHints.VALUE_FRACTIONALMETRICS_ON);
    g.setColor(Color.WHITE);
    g.fillRect(0, 0, p.width, p.height);
    // (a copy: drawing changes the transform it is given)
    painter.paint(
        vc,
        camera,
        bounds,
        new ImageGraphics(g),
        new AffineTransform(toImage),
        new Dimension(p.width, p.height));
    g.dispose();

    ByteArrayOutputStream png = new ByteArrayOutputStream();
    ImageIO.write(image, "png", png);
    r.png = Base64.getEncoder().encodeToString(png.toByteArray());
    r.width = p.width;
    r.height = p.height;
    r.zoom = zoom;
    r.cx = cx;
    r.cy = cy;

    Shown s = new Shown();
    s.viewContext = vc;
    s.camera = camera;
    s.toImage = toImage;
    shown.put(p.uri, s);
  }

  @JsonRequest("lfnvim/locate")
  public CompletableFuture<LocateResult> locate(LocateParams p) {
    return server.getRequestManager().runRead(cancel -> find(p));
  }

  private LocateResult find(LocateParams p) {
    Shown s = shown.get(p.uri);
    if (s == null) return null;
    try {
      Point2D at = s.toImage.inverseTransform(new Point2D.Double(p.x, p.y), null);
      // (an offscreen camera has no size, and Piccolo picks within its bounds only)
      s.camera.setBounds(-1e7, -1e7, 2e7, 2e7);
      Point2D local = s.camera.getViewTransformReference().transform(at, null);
      List<?> stack = s.camera.pick(local.getX(), local.getY(), 1).getNodeStackReference();
      // The figures at that point, innermost last: the innermost made from the source wins.
      for (int i = stack.size() - 1; i >= 0; i--) {
        if (!(stack.get(i) instanceof IKlighdNode.IKGraphElementNode node)) continue;
        for (EObject el = node.getViewModelElement(); el != null; el = el.eContainer()) {
          LocateResult r = source(s.viewContext, el);
          if (r != null) return r;
        }
      }
    } catch (Throwable e) {
      // (nothing found)
    }
    return null;
  }

  private static LocateResult source(ViewContext vc, EObject element) {
    Object src = vc.getSourceElement(element);
    if (src == null && element instanceof IPropertyHolder h) {
      src = h.getProperty(KlighdInternalProperties.MODEL_ELEMENT);
    }
    if (!(src instanceof EObject eo) || eo.eResource() == null) return null;
    ICompositeNode node = NodeModelUtils.findActualNodeFor(eo);
    if (node == null) return null;
    String text = node.getRootNode().getText();
    LocateResult r = new LocateResult();
    r.uri = eo.eResource().getURI().toString();
    r.range = new Range(position(text, node.getOffset()), position(text, node.getEndOffset()));
    r.kind = eo.eClass().getName();
    return r;
  }

  /** LSP position (line, UTF-16 column) of an offset into a text. */
  private static Position position(String text, int offset) {
    int line = 0, start = 0;
    offset = Math.min(offset, text.length());
    for (int i = 0; i < offset; i++) {
      if (text.charAt(i) == '\n') {
        line++;
        start = i + 1;
      }
    }
    return new Position(line, offset - start);
  }

  /** KLighD's figures of a view, painted onto any Graphics2D. */
  private static class Painter extends AbstractOffscreenRenderer {
    void build(ViewContext vc, KlighdMainCamera camera) {
      buildUpDiagram(vc, camera, new MapPropertyHolder());
    }

    PBounds bounds(KlighdMainCamera camera) {
      return getExportedBounds(camera, false);
    }

    void paint(
        ViewContext vc,
        KlighdMainCamera camera,
        PBounds bounds,
        ImageGraphics graphics,
        AffineTransform transform,
        Dimension size) {
      IExportBranding.Trim none = new IExportBranding.Trim(0, 0, 0, 0);
      DiagramExportConfig config =
          new DiagramExportConfig(vc, bounds, size)
              .setApplyCameraZoomLevel(false)
              .setTextLengths(false)
              .setExportSemanticData(false)
              .setBrandingsAndTrim(List.of(), none, none);
      drawDiagram(config, graphics, camera, transform, IDENTITY, new Rectangle(size));
    }

    @Override
    public IStatus render(ViewContext vc, OutputStream out, IPropertyHolder props) {
      return new Status(IStatus.ERROR, "lfnvim", "not an offscreen renderer");
    }
  }

  /**
   * KLighD's drawing calls onto a plain Graphics2D (an image's). Its SVG export graphics map them
   * onto Java2D already; only text needs adjusting to look as in the SVG.
   */
  private static class ImageGraphics extends KlighdAbstractSVGGraphics {
    ImageGraphics(Graphics2D g) {
      super(g);
    }

    /** KLighD measures text at 96 dpi: a font of n points is n * 96 / 72 pixels high. */
    @Override
    public void setFont(FontData fontData, int maxLineWidth) {
      super.setFont(fontData, maxLineWidth);
      Font f = getGraphicsDelegate().getFont();
      getGraphicsDelegate().setFont(f.deriveFont(fontData.getHeight() * 96f / 72f));
    }

    /** Text is placed by its top (the SVG writer moves it down by the font size, too). */
    @Override
    public void drawText(String text) {
      float size = getGraphicsDelegate().getFont().getSize2D();
      getGraphicsDelegate().translate(0, size);
      super.drawText(text);
      getGraphicsDelegate().translate(0, -size);
    }

    @Override
    public String getSVG() {
      return null;
    }

    @Override
    public void clear() {}

    @Override
    public void stream(OutputStream out) {}
  }
}

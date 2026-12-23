package org.lflang.diagram.lsp;

import com.google.inject.Injector;
import de.cau.cs.kieler.klighd.DiagramExportConfig;
import de.cau.cs.kieler.klighd.IExportBranding;
import de.cau.cs.kieler.klighd.LightDiagramServices;
import de.cau.cs.kieler.klighd.SynthesisOption;
import de.cau.cs.kieler.klighd.ViewContext;
import de.cau.cs.kieler.klighd.internal.util.KlighdInternalProperties;
import de.cau.cs.kieler.klighd.kgraph.KGraphElement;
import de.cau.cs.kieler.klighd.kgraph.KNode;
import de.cau.cs.kieler.klighd.kgraph.KShapeLayout;
import de.cau.cs.kieler.klighd.piccolo.IKlighdNode;
import de.cau.cs.kieler.klighd.piccolo.export.AbstractOffscreenRenderer;
import de.cau.cs.kieler.klighd.piccolo.export.KlighdAbstractSVGGraphics;
import de.cau.cs.kieler.klighd.piccolo.internal.nodes.KEdgeNode;
import de.cau.cs.kieler.klighd.piccolo.internal.nodes.KNodeNode;
import de.cau.cs.kieler.klighd.piccolo.internal.nodes.KlighdMainCamera;
import de.cau.cs.kieler.klighd.util.KlighdProperties;
import de.cau.cs.kieler.klighd.util.KlighdSynthesisProperties;
import edu.umd.cs.piccolo.PNode;
import edu.umd.cs.piccolo.PRoot;
import edu.umd.cs.piccolo.util.PBounds;
import java.awt.BasicStroke;
import java.awt.Color;
import java.awt.Dimension;
import java.awt.Font;
import java.awt.Graphics2D;
import java.awt.Rectangle;
import java.awt.RenderingHints;
import java.awt.geom.AffineTransform;
import java.awt.geom.Path2D;
import java.awt.geom.Point2D;
import java.awt.geom.Rectangle2D;
import java.awt.geom.RoundRectangle2D;
import java.awt.image.BufferedImage;
import java.io.ByteArrayOutputStream;
import java.io.OutputStream;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Collections;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import javax.imageio.ImageIO;
import org.eclipse.core.runtime.IStatus;
import org.eclipse.core.runtime.Status;
import org.eclipse.elk.graph.properties.IPropertyHolder;
import org.eclipse.elk.graph.properties.MapPropertyHolder;
import org.eclipse.emf.ecore.EObject;
import org.eclipse.emf.ecore.util.EcoreUtil;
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
import org.eclipse.xtext.nodemodel.ILeafNode;
import org.eclipse.xtext.nodemodel.util.NodeModelUtils;
import org.lflang.diagram.synthesis.action.MemorizingExpandCollapseAction;
import org.lflang.diagram.synthesis.util.NamedInstanceUtil;
import org.lflang.generator.NamedInstance;
import org.lflang.generator.ReactorInstance;

/**
 * Diagrams drawn by the language server as PNG images, for editors that show pictures but have no
 * browser (lf.nvim in kitty or Ghostty). KLighD lays the diagram out and builds its figures as for
 * an SVG export; here they are painted onto an image instead.
 *
 * <ul>
 *   <li>{@code lfnvim/version}: the version of these requests (an editor checks for them).
 *   <li>{@code lfnvim/render}: the diagram of a document as a PNG of a given size, fitted to it or
 *       at a given zoom and centre, with an element highlighted (selected).
 *   <li>{@code lfnvim/locate}: what is at a point of the last image of a document.
 *   <li>{@code lfnvim/toggle}: expand or collapse the reactor at a point of the last image.
 *   <li>{@code lfnvim/elements}: where the reactors are in the last image.
 *   <li>{@code lfnvim/options}, {@code lfnvim/setOption}: the diagram's synthesis options.
 * </ul>
 */
public class NvimRenderExtension implements ILanguageServerExtension {
  /**
   * Grows when requests are added or gain fields. Clients accept this version or later, so a
   * request is never changed incompatibly: a new one is added instead.
   */
  public static final int VERSION = 2;

  /** Fitting never zooms in further than this. */
  private static final double MAX_FIT_ZOOM = 2.0;

  /** Margin, in pixels, of a fitted diagram. */
  private static final int FIT_MARGIN = 10;

  /** The selection: as in the browser viewer. */
  private static final Color SELECTION = new Color(0x1e, 0x88, 0xe5);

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
    /** The element to highlight (a key from lfnvim/locate or an earlier render). */
    public String select;
    /** Or: highlight what shows the code at this position. */
    public SourcePosition selectAt;
  }

  public static class SourcePosition {
    public String uri;
    public int line;
    public int character;
  }

  public static class RenderResult {
    /** The image, base64. */
    public String png;

    public int width;
    public int height;
    public double zoom;
    public double cx;
    public double cy;
    /** The highlighted element (null: none), and its extent in the image. */
    public String selected;

    public double[] selectedBox;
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
    /** The source of the element. */
    public String uri;

    public Range range;
    /** What was found (e.g. Reactor, Instantiation, Connection). */
    public String kind;
    /** The element, for lfnvim/render's select. */
    public String key;
    /** A reactor that can be expanded or collapsed (lfnvim/toggle). */
    public boolean expandable;
  }

  public static class ToggleResult {
    public boolean done;
    public boolean expanded;
  }

  public static class Element {
    /** Extent in the image: x, y, width, height. */
    public double[] box;

    public String key;
    public String name;
  }

  public static class Option {
    public String id;
    public String name;
    /** check, choice, range, text, separator or category */
    public String type;

    public Object value;
    public List<?> values;
    public Double min;
    public Double max;
    public Double step;
    /** The id of the category it is in. */
    public String category;
  }

  public static class SetOptionParams {
    public String id;
    public Object value;
  }

  /** A diagram element in the last image. */
  private static class Item {
    PNode node;
    KGraphElement element;
    /** What it was made from, and the instance it shows (reactors, ports, reactions, ...). */
    EObject source;

    NamedInstance<?> instance;
    String key;
  }

  /** What the last image of a document shows. */
  private static class Shown {
    ViewContext viewContext;
    KlighdMainCamera camera;
    AffineTransform toImage;
    List<Item> items;
  }

  /** Drawings of this many documents are kept (the last ones drawn), for clicks on them. */
  private static final int MAX_SHOWN = 8;

  private final Map<String, Shown> shown =
      Collections.synchronizedMap(
          new LinkedHashMap<>(16, 0.75f, true) {
            @Override
            protected boolean removeEldestEntry(Map.Entry<String, Shown> eldest) {
              return size() > MAX_SHOWN;
            }
          });

  /**
   * Held while LF's synthesis runs and while its memorized expansion states change: they are a
   * plain WeakHashMap (whose reads change it too).
   */
  private static final Object EXPANSION_LOCK = new Object();

  /** Synthesis options seen (by id) and the values set. */
  private final Map<String, SynthesisOption> options = new ConcurrentHashMap<>();

  private final Map<String, Object> optionValues = new ConcurrentHashMap<>();

  /**
   * Keys of LF's memorized expansion states (a weak map: an entry stays while its key is
   * referenced).
   */
  private final Set<String> expansionKeys = ConcurrentHashMap.newKeySet();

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

  // ---------------------------------------------------------------------------------------------
  // Drawing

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
    Map<SynthesisOption, Object> values = new LinkedHashMap<>();
    optionValues.forEach(
        (id, value) -> {
          SynthesisOption o = options.get(id);
          if (o != null) values.put(o, value);
        });
    ViewContext vc;
    synchronized (EXPANSION_LOCK) {
      vc =
          LightDiagramServices.translateModel2(
              model, null, new KlighdSynthesisProperties().configureSynthesisOptionValues(values));
    }
    if (vc == null) {
      r.error = "no diagram for " + p.uri;
      return;
    }
    for (SynthesisOption o : vc.getDisplayedSynthesisOptions()) {
      if (o.getId() != null) options.put(o.getId(), o);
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
    try {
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
    } finally {
      g.dispose();
    }

    Shown s = new Shown();
    s.viewContext = vc;
    s.camera = camera;
    s.toImage = toImage;
    s.items = items(vc, camera);

    List<Item> selected = selection(s, p);
    if (!selected.isEmpty()) {
      r.selected = selected.get(0).key;
      // (a new context: drawing the diagram leaves its transform and clip in the old one)
      Graphics2D h = image.createGraphics();
      Rectangle2D box;
      try {
        h.setRenderingHint(RenderingHints.KEY_ANTIALIASING, RenderingHints.VALUE_ANTIALIAS_ON);
        box = highlight(h, s, selected, zoom);
      } finally {
        h.dispose();
      }
      if (box != null) {
        r.selectedBox = new double[] {box.getX(), box.getY(), box.getWidth(), box.getHeight()};
      }
    }

    ByteArrayOutputStream png = new ByteArrayOutputStream();
    ImageIO.write(image, "png", png);
    r.png = Base64.getEncoder().encodeToString(png.toByteArray());
    r.width = p.width;
    r.height = p.height;
    r.zoom = zoom;
    r.cx = cx;
    r.cy = cy;
    shown.put(p.uri, s);
  }

  /** The diagram elements in a drawing: nodes, ports and edges, with what they show. */
  private static List<Item> items(ViewContext vc, KlighdMainCamera camera) {
    List<Item> out = new ArrayList<>();
    List<PNode> stack = new ArrayList<>();
    stack.add(camera.getDisplayedKNodeNode());
    while (!stack.isEmpty()) {
      PNode n = stack.remove(stack.size() - 1);
      if (n != camera.getDisplayedKNodeNode()
          && n instanceof IKlighdNode.IKGraphElementNode ge
          && ge.getViewModelElement() != null) {
        KGraphElement el = ge.getViewModelElement();
        Item it = new Item();
        it.node = n;
        it.element = el;
        it.instance = NamedInstanceUtil.getLinkedInstance(el);
        Object src = vc.getSourceElement(el);
        if (src == null) src = el.getProperty(KlighdInternalProperties.MODEL_ELEMENT);
        it.source = src instanceof EObject eo ? eo : null;
        it.key = key(it);
        if (it.key != null && !(el instanceof de.cau.cs.kieler.klighd.kgraph.KLabel)) out.add(it);
      }
      for (int i = n.getChildrenCount() - 1; i >= 0; i--) stack.add(n.getChild(i));
    }
    return out;
  }

  /** Names an element so that the next drawing of the same model has the same name for it. */
  private static String key(Item it) {
    String kind = it.element.eClass().getName();
    if (it.instance != null) {
      return kind + ":" + it.instance.getClass().getSimpleName() + ":" + it.instance.uniqueID();
    }
    if (it.source != null && it.source.eResource() != null) {
      return kind + ":" + EcoreUtil.getURI(it.source);
    }
    return null;
  }

  /** The elements to highlight. */
  private static List<Item> selection(Shown s, RenderParams p) {
    List<Item> out = new ArrayList<>();
    if (p.select != null) {
      for (Item it : s.items) if (p.select.equals(it.key)) out.add(it);
    } else if (p.selectAt != null) {
      EObject at = objectAt(s, p.selectAt);
      // the innermost element of the code that the diagram shows
      for (EObject eo = at; eo != null && out.isEmpty(); eo = eo.eContainer()) {
        for (Item it : s.items) {
          if (it.instance != null && it.instance.getDefinition() == eo) out.add(it);
        }
        if (out.isEmpty()) for (Item it : s.items) if (it.source == eo) out.add(it);
      }
      // (a whole reactor definition is the diagram itself: nothing to point at)
      if (!out.isEmpty() && top(s, out.get(0))) {
        out.clear();
      }
      if (!out.isEmpty()) {
        // the same key (e.g. the instances of one definition): the first one's
        String k = out.get(0).key;
        out.removeIf(it -> !it.key.equals(k));
      }
    }
    return out;
  }

  /** The outermost node (the main reactor, or the reactor drawn). */
  private static boolean top(Shown s, Item it) {
    return it.node instanceof KNodeNode kn
        && kn.getParentKNodeNode() == s.camera.getDisplayedKNodeNode();
  }

  /** The model object at a source position (in the drawn file or one it imports). */
  private static EObject objectAt(Shown s, SourcePosition pos) {
    for (Item it : s.items) {
      if (it.source == null || it.source.eResource() == null) continue;
      if (!it.source.eResource().getURI().toString().equals(normalize(pos.uri))) continue;
      ICompositeNode node = NodeModelUtils.getNode(EcoreUtil.getRootContainer(it.source));
      if (node == null) return null;
      // (the whole document: the model's node starts after a leading comment)
      ICompositeNode root = node.getRootNode();
      String text = root.getText();
      int offset = offset(text, pos.line, pos.character);
      ILeafNode leaf = NodeModelUtils.findLeafNodeAtOffset(root, offset);
      return leaf == null ? null : NodeModelUtils.findActualSemanticObjectFor(leaf);
    }
    return null;
  }

  private static String normalize(String uri) {
    return serverInjector.getInstance(UriExtensions.class).toUri(uri).toString();
  }

  /** Outline the selected elements; their extent in the image. */
  private static Rectangle2D highlight(Graphics2D g, Shown s, List<Item> items, double zoom) {
    Rectangle2D all = null;
    float width = (float) Math.max(2.0, Math.min(4.0, 2.0 * zoom));
    g.setColor(SELECTION);
    g.setStroke(new BasicStroke(width, BasicStroke.CAP_ROUND, BasicStroke.JOIN_ROUND));
    for (Item it : items) {
      java.awt.Shape shape = shape(it, s.toImage, width);
      if (shape == null) continue;
      g.draw(shape);
      Rectangle2D b = shape.getBounds2D();
      all = all == null ? b : all.createUnion(b);
    }
    return all;
  }

  /** An item's outline in the image. */
  private static java.awt.Shape shape(Item it, AffineTransform toImage, float pad) {
    if (it.node instanceof KEdgeNode edge) {
      Point2D[] pts = edge.getBendPoints();
      if (pts == null || pts.length < 2) return null;
      Path2D.Double path = new Path2D.Double();
      for (int i = 0; i < pts.length; i++) {
        Point2D q = toImage.transform(edge.localToGlobal((Point2D) pts[i].clone()), null);
        if (i == 0) path.moveTo(q.getX(), q.getY());
        else path.lineTo(q.getX(), q.getY());
      }
      return path;
    }
    if (it.element instanceof KShapeLayout l) {
      Rectangle2D local = new PBounds(0, 0, l.getWidth(), l.getHeight());
      Rectangle2D global = it.node.localToGlobal(local);
      Rectangle2D b = toImage.createTransformedShape(global).getBounds2D();
      return new RoundRectangle2D.Double(
          b.getX() - pad, b.getY() - pad, b.getWidth() + 2 * pad, b.getHeight() + 2 * pad, 8, 8);
    }
    return null;
  }

  // ---------------------------------------------------------------------------------------------
  // What is where

  @JsonRequest("lfnvim/locate")
  public CompletableFuture<LocateResult> locate(LocateParams p) {
    return server.getRequestManager().runRead(cancel -> find(p));
  }

  /** The diagram elements at a point of the last image, innermost first. */
  private static List<IKlighdNode.IKGraphElementNode> at(Shown s, double x, double y)
      throws Exception {
    Point2D at = s.toImage.inverseTransform(new Point2D.Double(x, y), null);
    // (an offscreen camera has no size, and Piccolo picks within its bounds only)
    s.camera.setBounds(-1e7, -1e7, 2e7, 2e7);
    Point2D local = s.camera.getViewTransformReference().transform(at, null);
    List<?> stack = s.camera.pick(local.getX(), local.getY(), 1).getNodeStackReference();
    List<IKlighdNode.IKGraphElementNode> out = new ArrayList<>();
    for (int i = stack.size() - 1; i >= 0; i--) {
      if (stack.get(i) instanceof IKlighdNode.IKGraphElementNode node) out.add(node);
    }
    return out;
  }

  private LocateResult find(LocateParams p) {
    Shown s = shown.get(p.uri);
    if (s == null) return null;
    try {
      // The innermost figure made from the source wins.
      for (IKlighdNode.IKGraphElementNode node : at(s, p.x, p.y)) {
        for (EObject el = node.getViewModelElement(); el != null; el = el.eContainer()) {
          LocateResult r = source(s.viewContext, el);
          if (r == null) continue;
          // (a label is no item: the element it labels is)
          Item item = null;
          for (EObject e = el; e != null && item == null; e = e.eContainer()) item = itemOf(s, e);
          r.key = item == null ? null : item.key;
          r.expandable = expandable(node.getViewModelElement()) != null;
          return r;
        }
      }
    } catch (Throwable e) {
      // (nothing found)
    }
    return null;
  }

  private static Item itemOf(Shown s, EObject element) {
    for (Item it : s.items) if (it.element == element) return it;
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

  /** Offset into a text of an LSP position. */
  private static int offset(String text, int line, int character) {
    int offset = 0;
    for (int l = 0; l < line && offset >= 0; l++) {
      offset = text.indexOf('\n', offset);
      if (offset >= 0) offset++;
    }
    if (offset < 0) return text.length();
    int end = text.indexOf('\n', offset);
    return Math.min(offset + character, end < 0 ? text.length() : end);
  }

  @JsonRequest("lfnvim/elements")
  public CompletableFuture<List<Element>> elements(LocateParams p) {
    return server
        .getRequestManager()
        .runRead(
            cancel -> {
              List<Element> out = new ArrayList<>();
              Shown s = shown.get(p.uri);
              if (s == null) return out;
              for (Item it : s.items) {
                if (!(it.element instanceof KNode)
                    || top(s, it)) continue;
                java.awt.Shape shape = shape(it, s.toImage, 0);
                if (shape == null) continue;
                Rectangle2D b = shape.getBounds2D();
                Element e = new Element();
                e.box = new double[] {b.getX(), b.getY(), b.getWidth(), b.getHeight()};
                e.key = it.key;
                e.name = it.instance != null ? it.instance.getName() : null;
                out.add(e);
              }
              return out;
            });
  }

  // ---------------------------------------------------------------------------------------------
  // Expanding and collapsing reactors

  /** The reactor instance a node shows, if it can be expanded or collapsed. */
  private static ReactorInstance expandable(KGraphElement el) {
    for (EObject e = el; e != null; e = e.eContainer()) {
      if (e instanceof KNode node) {
        NamedInstance<?> inst = NamedInstanceUtil.getLinkedInstance(node);
        if (inst instanceof ReactorInstance ri) {
          return ri.isMainOrFederated() ? null : ri;
        }
        if (inst != null) return null; // (a reaction, timer, ...: not this one)
      }
    }
    return null;
  }

  @JsonRequest("lfnvim/toggle")
  public CompletableFuture<ToggleResult> toggle(LocateParams p) {
    return server
        .getRequestManager()
        .runRead(
            cancel -> {
              ToggleResult r = new ToggleResult();
              Shown s = shown.get(p.uri);
              if (s == null) return r;
              try {
                for (IKlighdNode.IKGraphElementNode node : at(s, p.x, p.y)) {
                  ReactorInstance ri = expandable(node.getViewModelElement());
                  if (ri == null) continue;
                  KNode kn = (KNode) nodeOf(node.getViewModelElement(), ri);
                  Boolean now = kn == null ? null : kn.getProperty(KlighdProperties.EXPAND);
                  r.expanded = !(now != null && now);
                  remember(ri.uniqueID(), r.expanded);
                  r.done = true;
                  return r;
                }
              } catch (Throwable e) {
                // (nothing to toggle)
              }
              return r;
            });
  }

  private static KGraphElement nodeOf(KGraphElement el, ReactorInstance ri) {
    for (EObject e = el; e != null; e = e.eContainer()) {
      if (e instanceof KNode n && NamedInstanceUtil.getLinkedInstance(n) == ri) return n;
    }
    return null;
  }

  /** Set LF's memorized expansion state (read by its synthesis) of a reactor instance. */
  @SuppressWarnings("unchecked")
  private void remember(String uniqueId, boolean expanded) throws ReflectiveOperationException {
    Field f = MemorizingExpandCollapseAction.class.getDeclaredField("EXPANSION_STATES");
    f.setAccessible(true);
    Map<Object, Boolean> states = (Map<Object, Boolean>) f.get(null);
    synchronized (EXPANSION_LOCK) {
      // Keep one key object per instance referenced: the map holds its keys weakly.
      String key = uniqueId;
      for (String k : expansionKeys) {
        if (k.equals(uniqueId)) key = k;
      }
      expansionKeys.add(key);
      // (put keeps the key object of an equal entry: replace the entry)
      states.remove(key);
      states.put(key, expanded);
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Synthesis options

  @JsonRequest("lfnvim/options")
  public CompletableFuture<List<Option>> options() {
    return server
        .getRequestManager()
        .runRead(
            cancel -> {
              List<Option> out = new ArrayList<>();
              Set<String> seen = new HashSet<>();
              // (the same options for every LF diagram: those of any drawing)
              Shown s;
              synchronized (shown) {
                s = shown.isEmpty() ? null : shown.values().iterator().next();
              }
              if (s == null) return out;
              for (SynthesisOption o : s.viewContext.getDisplayedSynthesisOptions()) {
                if (o.getId() == null || !seen.add(o.getId())) continue;
                out.add(describe(o, s.viewContext));
              }
              return out;
            });
  }

  private Option describe(SynthesisOption o, ViewContext vc) {
    Option r = new Option();
    r.id = o.getId();
    r.name = o.getName();
    r.type =
        o.isCheckOption()
            ? "check"
            : o.isChoiceOption()
                ? "choice"
                : o.isRangeOption()
                    ? "range"
                    : o.isTextOption() ? "text" : o.isCategory() ? "category" : "separator";
    Object v = optionValues.containsKey(o.getId()) ? optionValues.get(o.getId()) : null;
    r.value = v != null ? v : vc.getOptionValue(o);
    if (o.isChoiceOption()) {
      // (by name: the JSON writer would send enums by position)
      r.values = o.getValues().stream().map(String::valueOf).toList();
      r.value = String.valueOf(r.value);
    }
    if (o.isRangeOption() && o.getRange() != null) {
      r.min = o.getRange().getFirst().doubleValue();
      r.max = o.getRange().getSecond().doubleValue();
      r.step = o.getStepSize() == null ? null : o.getStepSize().doubleValue();
    }
    r.category = o.getCategory() == null ? null : o.getCategory().getId();
    return r;
  }

  @JsonRequest("lfnvim/setOption")
  public CompletableFuture<Boolean> setOption(SetOptionParams p) {
    SynthesisOption o = p.id == null ? null : options.get(p.id);
    if (o == null || p.value == null) return CompletableFuture.completedFuture(false);
    Object v = p.value;
    // (JSON numbers and booleans arrive as Gson's types)
    if (v instanceof com.google.gson.JsonPrimitive j) {
      v = j.isBoolean() ? (Object) j.getAsBoolean() : j.isNumber() ? j.getAsNumber() : j.getAsString();
    }
    Object initial = o.getInitialValue();
    if (v instanceof Number n) {
      if (initial instanceof Integer) v = n.intValue();
      else if (initial instanceof Float) v = n.floatValue();
      else if (initial instanceof Double) v = n.doubleValue();
    }
    if (o.isCheckOption() && !(v instanceof Boolean)) return CompletableFuture.completedFuture(false);
    if (o.isChoiceOption()) {
      Object named = null;
      for (Object c : o.getValues()) if (String.valueOf(c).equals(String.valueOf(v))) named = c;
      if (named == null) return CompletableFuture.completedFuture(false);
      v = named;
    }
    optionValues.put(p.id, v);
    return CompletableFuture.completedFuture(true);
  }

  // ---------------------------------------------------------------------------------------------
  // Painting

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

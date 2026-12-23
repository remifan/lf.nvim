package org.eclipse.swt.graphics;

import java.util.Arrays;

/**
 * Line drawing attributes, as in SWT (see RGB for why this replaces the stand-in). Defaults:
 * solid line (SWT.LINE_SOLID), flat cap (SWT.CAP_FLAT), miter join (SWT.JOIN_MITER).
 */
public class LineAttributes {
  public float width;
  public int style;
  public int cap;
  public int join;
  public float[] dash;
  public float dashOffset;
  public float miterLimit;

  public LineAttributes(float width) {
    this(width, 1, 1, 1, null, 0, 10);
  }

  public LineAttributes(float width, int cap, int join) {
    this(width, cap, join, 1, null, 0, 10);
  }

  public LineAttributes(
      float width, int cap, int join, int style, float[] dash, float dashOffset, float miterLimit) {
    this.width = width;
    this.cap = cap;
    this.join = join;
    this.style = style;
    this.dash = dash;
    this.dashOffset = dashOffset;
    this.miterLimit = miterLimit;
  }

  @Override
  public boolean equals(Object o) {
    return o == this
        || (o instanceof LineAttributes a
            && a.width == width
            && a.cap == cap
            && a.join == join
            && a.style == style
            && a.dashOffset == dashOffset
            && a.miterLimit == miterLimit
            && Arrays.equals(a.dash, dash));
  }

  @Override
  public int hashCode() {
    int h = Float.floatToIntBits(width);
    h = 31 * h + cap;
    h = 31 * h + join;
    h = 31 * h + style;
    h = 31 * h + Float.floatToIntBits(dashOffset);
    h = 31 * h + Float.floatToIntBits(miterLimit);
    return 31 * h + Arrays.hashCode(dash);
  }
}

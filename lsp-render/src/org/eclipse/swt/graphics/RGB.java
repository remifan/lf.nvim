package org.eclipse.swt.graphics;

/**
 * An RGB colour, as in SWT. The language server jar has a stand-in for SWT's graphics classes
 * without their fields; KLighD's drawing code reads them, so this full version replaces it.
 */
public final class RGB implements java.io.Serializable {
  static final long serialVersionUID = 3258415023461249074L;

  public int red;
  public int green;
  public int blue;

  public RGB(int red, int green, int blue) {
    if (red > 255 || red < 0 || green > 255 || green < 0 || blue > 255 || blue < 0) {
      throw new IllegalArgumentException("RGB out of range: " + red + ", " + green + ", " + blue);
    }
    this.red = red;
    this.green = green;
    this.blue = blue;
  }

  /** From hue (0-360), saturation and brightness (0-1). */
  public RGB(float hue, float saturation, float brightness) {
    int rgb = java.awt.Color.HSBtoRGB(hue / 360f, saturation, brightness);
    this.red = (rgb >> 16) & 0xFF;
    this.green = (rgb >> 8) & 0xFF;
    this.blue = rgb & 0xFF;
  }

  public float[] getHSB() {
    float[] hsb = java.awt.Color.RGBtoHSB(red, green, blue, null);
    hsb[0] *= 360f;
    return hsb;
  }

  @Override
  public boolean equals(Object o) {
    return o == this || (o instanceof RGB c && c.red == red && c.green == green && c.blue == blue);
  }

  @Override
  public int hashCode() {
    return (blue << 16) | (green << 8) | red;
  }

  @Override
  public String toString() {
    return "RGB {" + red + ", " + green + ", " + blue + "}";
  }
}

package org.eclipse.swt.graphics;

import java.util.Objects;

/**
 * A font description, as in SWT (see RGB for why this replaces the stand-in): name, height in
 * points and style (SWT.NORMAL 0, SWT.BOLD 1, SWT.ITALIC 2).
 */
public final class FontData {
  public String name;
  public float height;
  public int style;
  public byte[] string;
  String lang;
  String country;
  String variant;

  public FontData() {
    this("", 12, 0);
  }

  /** From the form of toString(): "1|name|height|style|...". */
  public FontData(String description) {
    this();
    if (description == null) throw new IllegalArgumentException("no font description");
    String[] parts = description.split("\\|");
    try {
      if (parts.length > 1) name = parts[1];
      if (parts.length > 2) height = Float.parseFloat(parts[2]);
      if (parts.length > 3) style = Integer.parseInt(parts[3]);
    } catch (NumberFormatException e) {
      throw new IllegalArgumentException("bad font description: " + description, e);
    }
  }

  public FontData(String name, int height, int style) {
    this(name, (float) height, style);
  }

  FontData(String name, float height, int style) {
    if (name == null) throw new IllegalArgumentException("no font name");
    if (height < 0) throw new IllegalArgumentException("negative font height");
    this.name = name;
    this.height = height;
    this.style = style & 3;
  }

  public String getName() {
    return name;
  }

  public void setName(String name) {
    if (name == null) throw new IllegalArgumentException("no font name");
    this.name = name;
  }

  public int getStyle() {
    return style;
  }

  public void setStyle(int style) {
    this.style = style & 3;
  }

  public int getHeight() {
    return (int) (0.5f + height);
  }

  float getHeightF() {
    return height;
  }

  public void setHeight(int height) {
    if (height < 0) throw new IllegalArgumentException("negative font height");
    this.height = height;
  }

  void setHeight(float height) {
    if (height < 0) throw new IllegalArgumentException("negative font height");
    this.height = height;
  }

  public String getLocale() {
    StringBuilder b = new StringBuilder();
    if (lang != null) b.append(lang);
    if (country != null) b.append('_').append(country);
    if (variant != null) b.append('_').append(variant);
    return b.toString();
  }

  public void setLocale(String locale) {
    lang = country = variant = null;
    if (locale == null) return;
    String[] p = locale.split("_", 3);
    lang = p.length > 0 && !p[0].isEmpty() ? p[0] : null;
    country = p.length > 1 ? p[1] : null;
    variant = p.length > 2 ? p[2] : null;
  }

  @Override
  public boolean equals(Object o) {
    return o == this
        || (o instanceof FontData f
            && Objects.equals(f.name, name)
            && f.height == height
            && f.style == style);
  }

  @Override
  public int hashCode() {
    return Objects.hashCode(name) ^ Float.floatToIntBits(height) ^ style;
  }

  @Override
  public String toString() {
    return "1|" + name + "|" + height + "|" + style + "|GTK|1|";
  }
}

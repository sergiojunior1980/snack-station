const MAX_SIDE = 1400;

export type LogoChoice = {
  id: string;
  label: string;
  file: File;
};

const choiceSets = [
  [
    { id: "ampliada", label: "Ampliada" },
    { id: "faixa", label: "Faixa" },
    { id: "selo", label: "Selo" },
  ],
  [
    { id: "empilhada", label: "Empilhada" },
    { id: "clara", label: "Clara" },
    { id: "marcante", label: "Marcante" },
  ],
  [
    { id: "lateral", label: "Lateral" },
    { id: "compacta", label: "Compacta" },
    { id: "quadro", label: "Quadro" },
  ],
] as const;

function sampleEdge(data: Uint8ClampedArray, width: number, height: number) {
  const indexes: number[] = [];
  const stepX = Math.max(1, Math.floor(width / 48));
  const stepY = Math.max(1, Math.floor(height / 48));
  const take = (x: number, y: number) => {
    const index = (y * width + x) * 4;
    if (data[index + 3] < 220) return;
    indexes.push(index);
  };
  for (let x = 0; x < width; x += stepX) {
    take(x, 0);
    take(x, height - 1);
  }
  for (let y = 0; y < height; y += stepY) {
    take(0, y);
    take(width - 1, y);
  }
  if (indexes.length < 8) return null;
  let red = 0;
  let green = 0;
  let blue = 0;
  for (const index of indexes) {
    red += data[index];
    green += data[index + 1];
    blue += data[index + 2];
  }
  red /= indexes.length;
  green /= indexes.length;
  blue /= indexes.length;
  let variance = 0;
  for (const index of indexes) {
    variance += (data[index] - red) ** 2 + (data[index + 1] - green) ** 2 + (data[index + 2] - blue) ** 2;
  }
  if (variance / indexes.length > 35 * 35) return null;
  return { red, green, blue };
}

function closeTo(data: Uint8ClampedArray, index: number, color: { red: number; green: number; blue: number }) {
  if (data[index + 3] < 16) return true;
  const distance = (data[index] - color.red) ** 2 + (data[index + 1] - color.green) ** 2 + (data[index + 2] - color.blue) ** 2;
  return distance <= 40 * 40;
}

function clearFlatBackground(data: Uint8ClampedArray, width: number, height: number, color: { red: number; green: number; blue: number }) {
  const seen = new Uint8Array(width * height);
  const queue: number[] = [];
  const push = (x: number, y: number) => {
    if (x < 0 || y < 0 || x >= width || y >= height) return;
    const pixel = y * width + x;
    if (seen[pixel]) return;
    if (!closeTo(data, pixel * 4, color)) return;
    seen[pixel] = 1;
    queue.push(pixel);
  };
  for (let x = 0; x < width; x += 1) {
    push(x, 0);
    push(x, height - 1);
  }
  for (let y = 0; y < height; y += 1) {
    push(0, y);
    push(width - 1, y);
  }
  for (let cursor = 0; cursor < queue.length; cursor += 1) {
    const pixel = queue[cursor];
    const x = pixel % width;
    const y = (pixel - x) / width;
    data[pixel * 4 + 3] = 0;
    push(x + 1, y);
    push(x - 1, y);
    push(x, y + 1);
    push(x, y - 1);
  }
  return queue.length;
}

function contentBounds(data: Uint8ClampedArray, width: number, height: number) {
  let left = width;
  let top = height;
  let right = 0;
  let bottom = 0;
  let count = 0;
  for (let y = 0; y < height; y += 1) {
    for (let x = 0; x < width; x += 1) {
      if (data[(y * width + x) * 4 + 3] < 16) continue;
      count += 1;
      if (x < left) left = x;
      if (y < top) top = y;
      if (x + 1 > right) right = x + 1;
      if (y + 1 > bottom) bottom = y + 1;
    }
  }
  if (!count || right <= left || bottom <= top) return null;
  return { left, top, right, bottom, count };
}

function opaqueCount(data: Uint8ClampedArray) {
  let count = 0;
  for (let index = 3; index < data.length; index += 4) {
    if (data[index] >= 16) count += 1;
  }
  return count;
}

function paint(color: { red: number; green: number; blue: number }) {
  return `rgb(${Math.round(color.red)} ${Math.round(color.green)} ${Math.round(color.blue)})`;
}

function palette(data: Uint8ClampedArray) {
  const buckets = new Map<string, { count: number; red: number; green: number; blue: number; score: number; light: number }>();
  for (let index = 0; index < data.length; index += 4) {
    if (data[index + 3] < 140) continue;
    const red = data[index];
    const green = data[index + 1];
    const blue = data[index + 2];
    const max = Math.max(red, green, blue);
    const min = Math.min(red, green, blue);
    const light = (red + green + blue) / 3;
    if (light < 14 || light > 246) continue;
    const saturation = max === 0 ? 0 : (max - min) / max;
    const key = `${red >> 4}-${green >> 4}-${blue >> 4}`;
    const current = buckets.get(key) ?? { count: 0, red: 0, green: 0, blue: 0, score: 0, light: 0 };
    current.count += 1;
    current.red += red;
    current.green += green;
    current.blue += blue;
    current.score += saturation;
    current.light += light;
    buckets.set(key, current);
  }
  const ranked = [...buckets.values()].filter((bucket) => bucket.count > 8);
  const accentBucket = [...ranked].sort((a, b) => b.score - a.score)[0];
  const inkBucket = [...ranked].sort((a, b) => a.light / a.count - b.light / b.count)[0];
  const fallback = { red: 184, green: 0, blue: 46 };
  const from = (bucket: typeof accentBucket | undefined) => bucket
    ? { red: bucket.red / bucket.count, green: bucket.green / bucket.count, blue: bucket.blue / bucket.count }
    : fallback;
  return { accent: from(accentBucket), ink: from(inkBucket ?? accentBucket) };
}

function roundRect(ctx: CanvasRenderingContext2D, x: number, y: number, width: number, height: number, radius: number) {
  ctx.beginPath();
  ctx.roundRect(x, y, width, height, radius);
}

function extractMark(data: Uint8ClampedArray) {
  let kept = 0;
  for (let index = 0; index < data.length; index += 4) {
    if (data[index + 3] < 140) continue;
    const red = data[index];
    const green = data[index + 1];
    const blue = data[index + 2];
    const max = Math.max(red, green, blue);
    const min = Math.min(red, green, blue);
    const light = (red + green + blue) / 3;
    const saturation = max === 0 ? 0 : (max - min) / max;
    const graphic = saturation > 0.38 && light > 45 && light < 235;
    const lettering = light > 236 && saturation < 0.12;
    if (graphic || lettering) {
      kept += 1;
      continue;
    }
    data[index + 3] = 0;
  }
  return kept > data.length / 4 * 0.012;
}

function enlarge(
  source: HTMLCanvasElement,
  bounds: { left: number; top: number; right: number; bottom: number },
) {
  const width = Math.max(1, bounds.right - bounds.left);
  const height = Math.max(1, bounds.bottom - bounds.top);
  const scale = Math.max(980 / Math.max(width, height), 1);
  const canvas = document.createElement("canvas");
  canvas.width = Math.round(width * scale);
  canvas.height = Math.round(height * scale);
  const context = canvas.getContext("2d");
  if (!context) return canvas;
  context.imageSmoothingEnabled = true;
  context.imageSmoothingQuality = "high";
  context.drawImage(source, bounds.left, bounds.top, width, height, 0, 0, canvas.width, canvas.height);
  return canvas;
}

function trimCanvas(source: HTMLCanvasElement) {
  const context = source.getContext("2d", { willReadFrequently: true });
  if (!context) return source;
  const bounds = contentBounds(context.getImageData(0, 0, source.width, source.height).data, source.width, source.height);
  if (!bounds) return source;
  const pad = Math.max(16, Math.round(Math.max(source.width, source.height) * 0.035));
  const left = Math.max(0, bounds.left - pad);
  const top = Math.max(0, bounds.top - pad);
  const width = Math.max(1, Math.min(source.width, bounds.right + pad) - left);
  const height = Math.max(1, Math.min(source.height, bounds.bottom + pad) - top);
  const output = document.createElement("canvas");
  output.width = width;
  output.height = height;
  const outputContext = output.getContext("2d");
  if (!outputContext) return source;
  outputContext.drawImage(source, left, top, width, height, 0, 0, width, height);
  return output;
}

function dress(mark: HTMLCanvasElement, style: string, accent: { red: number; green: number; blue: number }) {
  const color = paint(accent);
  const dark = paint({ red: accent.red * 0.22 + 22, green: accent.green * 0.16 + 14, blue: accent.blue * 0.12 + 12 });
  const light = paint({ red: Math.min(255, accent.red * 0.12 + 248), green: Math.min(255, accent.green * 0.1 + 246), blue: Math.min(255, accent.blue * 0.08 + 244) });
  if (style === "ampliada" || style === "compacta") return mark;
  if (style === "faixa" || style === "lateral") {
    const rail = Math.max(22, Math.round(mark.height * (style === "lateral" ? 0.2 : 0.09)));
    const gap = Math.round(mark.height * 0.07);
    const canvas = document.createElement("canvas");
    canvas.width = rail + gap + mark.width;
    canvas.height = mark.height;
    const context = canvas.getContext("2d");
    if (!context) return mark;
    context.fillStyle = color;
    const railHeight = Math.round(mark.height * 0.86);
    roundRect(context, 0, Math.round((mark.height - railHeight) / 2), rail, railHeight, rail / 2);
    context.fill();
    context.drawImage(mark, rail + gap, 0);
    return canvas;
  }
  if (style === "selo" || style === "quadro") {
    const pad = Math.round(Math.min(mark.width, mark.height) * (style === "quadro" ? 0.18 : 0.1));
    const canvas = document.createElement("canvas");
    canvas.width = mark.width + pad * 2;
    canvas.height = mark.height + pad * 2;
    const context = canvas.getContext("2d");
    if (!context) return mark;
    context.strokeStyle = color;
    context.lineWidth = Math.max(12, Math.round(pad * 0.4));
    roundRect(context, context.lineWidth, context.lineWidth, canvas.width - context.lineWidth * 2, canvas.height - context.lineWidth * 2, Math.max(24, pad));
    context.stroke();
    context.drawImage(mark, pad, pad);
    return canvas;
  }
  if (style === "empilhada") {
    const bar = Math.max(16, Math.round(mark.width * 0.045));
    const gap = bar * 2;
    const canvas = document.createElement("canvas");
    canvas.width = mark.width;
    canvas.height = bar * 2 + gap * 2 + mark.height;
    const context = canvas.getContext("2d");
    if (!context) return mark;
    context.fillStyle = color;
    const barWidth = Math.round(mark.width * 0.46);
    roundRect(context, (mark.width - barWidth) / 2, 0, barWidth, bar, bar / 2);
    context.fill();
    context.drawImage(mark, 0, bar + gap);
    roundRect(context, (mark.width - barWidth) / 2, bar + gap + mark.height + gap, barWidth, bar, bar / 2);
    context.fill();
    return canvas;
  }
  const pad = Math.round(Math.min(mark.width, mark.height) * 0.14);
  const canvas = document.createElement("canvas");
  canvas.width = mark.width + pad * 2;
  canvas.height = mark.height + pad * 2;
  const context = canvas.getContext("2d");
  if (!context) return mark;
  context.fillStyle = style === "marcante" ? dark : light;
  roundRect(context, 0, 0, canvas.width, canvas.height, Math.max(28, pad));
  context.fill();
  context.drawImage(mark, pad, pad);
  return canvas;
}

function pngFile(canvas: HTMLCanvasElement) {
  return new Promise<File>((resolve, reject) => {
    canvas.toBlob((blob) => {
      if (!blob) {
        reject(new Error("png"));
        return;
      }
      resolve(new File([blob], "logo.png", { type: "image/png" }));
    }, "image/png");
  });
}

export async function improveLogoChoices(source: Blob | string, round = 0): Promise<{ choices: LogoChoice[]; note: string }> {
  const blob = typeof source === "string" ? await (await fetch(source)).blob() : source;
  if (!blob.size) return { choices: [], note: "Não foi possível ler a logo." };
  const bitmap = await createImageBitmap(blob);
  const scale = Math.min(1, MAX_SIDE / Math.max(bitmap.width, bitmap.height));
  const width = Math.max(1, Math.round(bitmap.width * scale));
  const height = Math.max(1, Math.round(bitmap.height * scale));
  const canvas = document.createElement("canvas");
  canvas.width = width;
  canvas.height = height;
  const context = canvas.getContext("2d", { willReadFrequently: true });
  if (!context) return { choices: [], note: "Não foi possível ler a logo." };
  context.drawImage(bitmap, 0, 0, width, height);
  bitmap.close();
  const image = context.getImageData(0, 0, width, height);
  const original = new Uint8ClampedArray(image.data);
  const before = opaqueCount(original);
  const background = sampleEdge(image.data, width, height);
  if (background) {
    clearFlatBackground(image.data, width, height, background);
    const left = contentBounds(image.data, width, height);
    if (!left || left.count < before * 0.08) image.data.set(original);
  } else if (!extractMark(image.data)) {
    image.data.set(original);
  }
  const bounds = contentBounds(image.data, width, height);
  if (!bounds) return { choices: [], note: "Não foi possível ler a logo." };
  context.putImageData(image, 0, 0);
  const mark = enlarge(canvas, bounds);
  const colors = palette(image.data);
  const styles = choiceSets[((round % choiceSets.length) + choiceSets.length) % choiceSets.length];
  const choices: LogoChoice[] = [];
  for (const style of styles) {
    const file = await pngFile(trimCanvas(dress(mark, style.id, colors.accent)));
    choices.push({ id: `${style.id}-${round}`, label: style.label, file });
  }
  return {
    choices,
    note: "Escolha uma opção. Se nenhuma servir, peça outras. A logo da loja só muda quando você usar a escolhida.",
  };
}

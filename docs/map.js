// Lays out the contents like the app lays out a disk: the area of a tile is proportional to the length of its section.
(() => {
  const list = document.querySelector('.contents ol');
  const items = [...list.children].map((item) => {
    const section = document.querySelector(item.querySelector('a').getAttribute('href'));
    return { item, value: Math.max(section.textContent.length, 500) };
  });

  function layout() {
    list.classList.add('map');
    const width = list.clientWidth, height = list.clientHeight;
    const total = items.reduce((sum, one) => sum + one.value, 0);
    let rest = [...items].sort((a, b) => b.value - a.value).map((one) => ({ ...one, area: (one.value / total) * width * height }));
    let x = 0, y = 0, w = width, h = height;
    const worst = (row, side) => {
      const sum = row.reduce((s, one) => s + one.area, 0);
      return Math.max(...row.map((one) => Math.max((side * side * one.area) / (sum * sum), (sum * sum) / (side * side * one.area))));
    };
    while (rest.length) {
      const side = Math.min(w, h), row = [rest[0]];
      while (row.length < rest.length && worst([...row, rest[row.length]], side) <= worst(row, side)) row.push(rest[row.length]);
      const depth = row.reduce((s, one) => s + one.area, 0) / side;
      let offset = 0;
      for (const one of row) {
        const length = one.area / depth, style = one.item.style;
        const box = w >= h ? [x, y + offset, depth, length] : [x + offset, y, length, depth];
        [style.left, style.top, style.width, style.height] = box.map((n) => n + 'px');
        offset += length;
      }
      if (w >= h) { x += depth; w -= depth; } else { y += depth; h -= depth; }
      rest = rest.slice(row.length);
    }
  }
  layout();
  addEventListener('resize', layout);
})();

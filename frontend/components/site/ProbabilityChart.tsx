import s from "./deypay.module.css";

/**
 * A YES-probability line chart (0 to 100%). Pure SVG, no library. The line draws itself
 * once each time it mounts; give it a `key` to replay when the market changes.
 */
export function ProbabilityChart({
  data,
  width = 600,
  height = 220,
  grid = true,
  dark = false,
  className = "",
}: {
  data: number[];
  width?: number;
  height?: number;
  grid?: boolean;
  dark?: boolean;
  className?: string;
}) {
  const padY = 8;
  const x = (i: number) => (i / (data.length - 1)) * width;
  // Fit the axis to the data so movement is visible, with a little headroom.
  const lo = Math.max(0, Math.min(...data) - 8);
  const hi = Math.min(100, Math.max(...data) + 8);
  const y = (v: number) => padY + (1 - (v - lo) / (hi - lo || 1)) * (height - padY * 2);
  const line = data.map((v, i) => `${i ? "L" : "M"}${x(i).toFixed(1)} ${y(v).toFixed(1)}`).join(" ");
  const area = `${line} L${width} ${height} L0 ${height} Z`;
  const stroke = dark ? "var(--dp-plum-300)" : "var(--dp-plum)";
  const gridColor = dark ? "rgba(255,255,255,0.1)" : "var(--dp-line)";
  const gradientId = `dp-area-${width}-${height}-${dark ? "d" : "l"}`;

  return (
    <svg viewBox={`0 0 ${width} ${height}`} preserveAspectRatio="none" className={`block w-full overflow-visible ${className}`} aria-hidden="true">
      <defs>
        <linearGradient id={gradientId} x1="0" x2="0" y1="0" y2="1">
          <stop offset="0%" stopColor={stroke} stopOpacity="0.18" />
          <stop offset="100%" stopColor={stroke} stopOpacity="0" />
        </linearGradient>
      </defs>
      {grid &&
        [0.25, 0.5, 0.75].map((t) => lo + (hi - lo) * t).map((v, index) => (
          <line
            key={v}
            x1="0"
            x2={width}
            y1={y(v)}
            y2={y(v)}
            stroke={gridColor}
            strokeWidth="1"
            strokeDasharray={index === 1 ? "0" : "3 5"}
            vectorEffect="non-scaling-stroke"
          />
        ))}
      <path d={area} fill={`url(#${gradientId})`} className={s.chartArea} />
      <path
        d={line}
        fill="none"
        stroke={stroke}
        strokeWidth="2"
        strokeLinejoin="round"
        strokeLinecap="round"
        vectorEffect="non-scaling-stroke"
        pathLength={1}
        className={s.chartLine}
      />
    </svg>
  );
}

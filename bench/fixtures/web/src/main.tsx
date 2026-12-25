import { format } from "date-fns";
import { Activity } from "lucide-react";
import { createRoot } from "react-dom/client";
import { Line, LineChart, XAxis, YAxis } from "recharts";

const points = Array.from({ length: 50 }, (_, day) => ({
  day: format(new Date(2026, 0, day + 1), "d MMM"),
  value: Math.sin(day / 5),
}));

function App() {
  return (
    <main>
      <h1>
        <Activity /> Readings
      </h1>
      <LineChart width={800} height={400} data={points}>
        <XAxis dataKey="day" />
        <YAxis />
        <Line dataKey="value" />
      </LineChart>
    </main>
  );
}

const root = document.getElementById("root");
if (root) createRoot(root).render(<App />);

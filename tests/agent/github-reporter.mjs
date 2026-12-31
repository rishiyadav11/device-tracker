// Puts failed tests and the kill-test totals on the run's summary page.
export default async function* report(source) {
  const esc = (s) => s.replace(/%/g, "%25").replace(/\r?\n/g, "%0A");
  for await (const { type, data } of source) {
    if (type === "test:fail") {
      const e = data.details.error;
      yield `::error title=${esc(data.name).replace(/[:,]/g, " ")}::${esc(String(e?.cause?.stack ?? e?.message ?? e))}\n`;
    } else if (type === "test:stdout" && data.message.startsWith("# killed")) {
      yield `::notice title=Kill test::${esc(data.message.trim())}\n`;
    }
  }
}

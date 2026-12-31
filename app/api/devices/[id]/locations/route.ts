import { NextResponse } from "next/server";
import { and, eq, inArray, isNull, lte, sql } from "drizzle-orm";
import { auth } from "@/lib/auth";
import { db } from "@/lib/db";
import { authenticateDevice } from "@/lib/device-auth";
import { getDeviceForUser, getLocationHistory } from "@/lib/queries";
import { checkRateLimit } from "@/lib/rate-limit";
import { devices, locations, pingRequests } from "@/lib/schema";
import { locationBatchSchema, queuedLocationSchema } from "@/lib/validation";

export async function GET(
  req: Request,
  { params }: { params: Promise<{ id: string }> },
) {
  const session = await auth();
  if (!session?.user?.id) {
    return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  }
  const { id } = await params;

  const device = await getDeviceForUser(session.user.id, id);
  if (!device) {
    return NextResponse.json({ error: "Not found" }, { status: 404 });
  }

  const url = new URL(req.url);
  const limit = Math.min(Number(url.searchParams.get("limit")) || 100, 500);

  const rows = await getLocationHistory(id, limit);

  return NextResponse.json({ locations: rows });
}

// Takes locations the Windows agent saved while it couldn't upload. The agent
// deletes its copy of exactly the ids listed in `accepted`, so an id may only
// be listed once its row is stored. Sending the same batch again is safe.
export async function POST(
  req: Request,
  { params }: { params: Promise<{ id: string }> },
) {
  const { id: deviceId } = await params;

  if (!checkRateLimit(`locations:${deviceId}`, 60, 60_000)) {
    return NextResponse.json({ error: "Too many requests" }, { status: 429 });
  }

  const device = await authenticateDevice(req, deviceId);
  if (!device) {
    return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
  }

  const batch = locationBatchSchema.safeParse(await req.json().catch(() => null));
  if (!batch.success) {
    return NextResponse.json(
      { error: batch.error.issues[0]?.message ?? "Invalid input" },
      { status: 400 },
    );
  }

  const now = new Date();
  // How far the PC's clock is behind ours; applied to every capture time.
  const clockOffset = now.getTime() - Date.parse(batch.data.sentAt);

  const rows: (typeof locations.$inferInsert & { id: string; capturedAt: Date })[] = [];
  const rejected: { id: string; error: string }[] = [];
  for (const item of batch.data.locations) {
    const parsed = queuedLocationSchema.safeParse(item);
    if (parsed.success) {
      const { capturedAt, ...rest } = parsed.data;
      const correctedMs = Date.parse(capturedAt) + clockOffset;
      rows.push({
        ...rest,
        deviceId: device.id,
        capturedAt: new Date(Math.min(correctedMs, now.getTime())),
      });
    } else {
      rejected.push({
        id: String((item as { id?: unknown } | null)?.id ?? ""),
        error: parsed.error.issues[0]?.message ?? "Invalid location",
      });
    }
  }

  if (rows.length === 0) return NextResponse.json({ accepted: [], rejected });

  await db.insert(locations).values(rows).onConflictDoNothing({ target: locations.id });
  const stored = await db
    .select({ id: locations.id })
    .from(locations)
    .where(
      and(
        eq(locations.deviceId, device.id),
        inArray(locations.id, rows.map((r) => r.id)),
      ),
    );

  // Old locations arriving late must not make the device look recently seen,
  // or answer a "Locate now" that was requested after they were taken.
  const newest = new Date(Math.max(...rows.map((r) => r.capturedAt.getTime())));
  await db
    .update(devices)
    .set({
      lastSeenAt: sql`greatest(${devices.lastSeenAt}, ${newest.toISOString()}::timestamptz)`,
    })
    .where(eq(devices.id, device.id));
  await db
    .update(pingRequests)
    .set({ fulfilledAt: now })
    .where(
      and(
        eq(pingRequests.deviceId, device.id),
        isNull(pingRequests.fulfilledAt),
        lte(pingRequests.requestedAt, newest),
      ),
    );

  return NextResponse.json({ accepted: stored.map((r) => r.id), rejected });
}

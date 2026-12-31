import { z } from "zod";

export const registerSchema = z.object({
  name: z.string().trim().min(1, "Name is required").max(100),
  email: z.string().trim().toLowerCase().email("Enter a valid email"),
  password: z.string().min(8, "Password must be at least 8 characters").max(72),
});

export const deviceCreateSchema = z.object({
  name: z.string().trim().min(1, "Device name is required").max(100),
  type: z.enum(["laptop", "phone", "tablet", "other"]),
});

export const locationReportSchema = z.object({
  lat: z.number().min(-90).max(90),
  lng: z.number().min(-180).max(180),
  accuracyMeters: z.number().nonnegative().optional(),
  source: z.enum(["gps", "ip"]).default("gps"),
});

// Uploads from the Windows agent's on-disk queue. `id` is created on the PC and
// becomes the row's primary key, which is what makes a repeated upload harmless.
export const queuedLocationSchema = locationReportSchema.extend({
  id: z.uuid(),
  capturedAt: z.iso.datetime(),
});

// Items are checked one by one, so a single bad one can't block the rest.
export const locationBatchSchema = z.object({
  sentAt: z.iso.datetime(),
  locations: z.array(z.unknown()).min(1).max(200),
});

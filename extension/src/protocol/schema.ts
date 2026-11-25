// Strict structural validation: unknown keys, wrong types and out-of-range values are all errors.

export class SchemaError extends Error {
  constructor(
    readonly path: string,
    detail: string,
  ) {
    super(`${path}: ${detail}`);
    this.name = "SchemaError";
  }
}

export type Check<T> = (value: unknown, path: string) => T;

export function isPlainObject(value: unknown): value is Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return false;
  const proto: unknown = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

export function object<S extends Record<string, Check<unknown>>>(
  shape: S,
): Check<{ [K in keyof S]: ReturnType<S[K]> }> {
  const keys = Object.keys(shape);
  return (value, path) => {
    if (!isPlainObject(value)) throw new SchemaError(path, "expected object");
    for (const key of Object.keys(value)) {
      if (!Object.hasOwn(shape, key)) throw new SchemaError(`${path}.${key}`, "unknown field");
    }
    const out: Record<string, unknown> = {};
    for (const key of keys) {
      if (!Object.hasOwn(value, key)) throw new SchemaError(`${path}.${key}`, "missing field");
      out[key] = (shape[key] as Check<unknown>)(value[key], `${path}.${key}`);
    }
    return out as { [K in keyof S]: ReturnType<S[K]> };
  };
}

export function integer(min: number, max: number): Check<number> {
  return (value, path) => {
    if (typeof value !== "number" || !Number.isSafeInteger(value)) throw new SchemaError(path, "expected integer");
    if (value < min || value > max) throw new SchemaError(path, `out of range [${min}, ${max}]`);
    return value;
  };
}

export function string(pattern: RegExp, maxLength: number): Check<string> {
  return (value, path) => {
    if (typeof value !== "string") throw new SchemaError(path, "expected string");
    if (value.length > maxLength) throw new SchemaError(path, `longer than ${maxLength}`);
    if (!pattern.test(value)) throw new SchemaError(path, "malformed");
    return value;
  };
}

export function literal<T extends string | number>(expected: T): Check<T> {
  return (value, path) => {
    if (value !== expected) throw new SchemaError(path, `expected ${JSON.stringify(expected)}`);
    return expected;
  };
}

export function oneOf<T extends string>(allowed: readonly T[]): Check<T> {
  return (value, path) => {
    if (typeof value !== "string" || !(allowed as readonly string[]).includes(value)) {
      throw new SchemaError(path, "unknown value");
    }
    return value as T;
  };
}

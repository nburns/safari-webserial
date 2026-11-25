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

const OPTIONAL = Symbol("optional");
export type OptionalCheck<T> = Check<T | undefined> & { [OPTIONAL]: true };

/** A field that may be absent (but, when present, must pass `check`; `undefined` is not "present"). */
export function optional<T>(check: Check<T>): OptionalCheck<T> {
  const c = ((value: unknown, path: string) => check(value, path)) as OptionalCheck<T>;
  c[OPTIONAL] = true;
  return c;
}

function isOptional(check: Check<unknown>): boolean {
  return (check as Partial<OptionalCheck<unknown>>)[OPTIONAL] === true;
}

export function isPlainObject(value: unknown): value is Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return false;
  const proto: unknown = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

type Shaped<S extends Record<string, Check<unknown>>> = {
  [K in keyof S as S[K] extends OptionalCheck<unknown> ? never : K]: ReturnType<S[K]>;
} & {
  [K in keyof S as S[K] extends OptionalCheck<unknown> ? K : never]?: Exclude<ReturnType<S[K]>, undefined>;
};

export function object<S extends Record<string, Check<unknown>>>(shape: S): Check<Shaped<S>> {
  const keys = Object.keys(shape);
  return (value, path) => {
    if (!isPlainObject(value)) throw new SchemaError(path, "expected object");
    for (const key of Object.keys(value)) {
      if (!Object.hasOwn(shape, key)) throw new SchemaError(`${path}.${key}`, "unknown field");
    }
    const out: Record<string, unknown> = {};
    for (const key of keys) {
      const check = shape[key] as Check<unknown>;
      if (!Object.hasOwn(value, key)) {
        if (isOptional(check)) continue;
        throw new SchemaError(`${path}.${key}`, "missing field");
      }
      out[key] = check(value[key], `${path}.${key}`);
    }
    return out as Shaped<S>;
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

export function boolean(): Check<boolean> {
  return (value, path) => {
    if (typeof value !== "boolean") throw new SchemaError(path, "expected boolean");
    return value;
  };
}

export function oneOfNumbers<T extends number>(allowed: readonly T[]): Check<T> {
  return (value, path) => {
    if (typeof value !== "number" || !(allowed as readonly number[]).includes(value)) {
      throw new SchemaError(path, "unknown value");
    }
    return value as T;
  };
}

export function array<T>(element: Check<T>, maxLength: number): Check<T[]> {
  return (value, path) => {
    if (!Array.isArray(value)) throw new SchemaError(path, "expected array");
    if (value.length > maxLength) throw new SchemaError(path, `more than ${maxLength} elements`);
    return value.map((item, i) => element(item, `${path}[${i}]`));
  };
}

/** A value that may be `null` (but not absent). */
export function nullable<T>(check: Check<T>): Check<T | null> {
  return (value, path) => (value === null ? null : check(value, path));
}

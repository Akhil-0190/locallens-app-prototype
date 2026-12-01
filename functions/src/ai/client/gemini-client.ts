/**
 * Centralized Gemini Client Wrapper using @google/genai
 * Handles client instantiation, request timeouts, and exponential backoff retry.
 */

import { GoogleGenAI } from '@google/genai';
import { getAIConfig } from '../config/env.js';
import {
  AIAuthenticationError,
  AIRateLimitError,
  AIModelUnavailableError,
  AITimeoutError,
  AIBaseError,
} from '../errors/ai-errors.js';

let cachedClient: GoogleGenAI | null = null;

/**
 * Returns a singleton instance of GoogleGenAI using configured credentials.
 * Throws AIAuthenticationError if API key is not present.
 */
export function getGeminiClient(): GoogleGenAI {
  if (cachedClient) {
    return cachedClient;
  }

  const config = getAIConfig();
  if (!config.hasApiKey) {
    throw new AIAuthenticationError(
      'Cannot initialize GoogleGenAI client: GEMINI_API_KEY environment variable is not set.'
    );
  }

  cachedClient = new GoogleGenAI({
    apiKey: config.apiKey,
  });

  return cachedClient;
}

/**
 * Helper delay function for exponential backoff
 */
function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * Normalizes raw SDK/network errors into typed AI errors.
 */
export function normalizeApiError(error: any, modelId: string): AIBaseError {
  const message = error?.message || String(error);
  const status = error?.status || error?.statusCode;

  // 401/403 Invalid API key or permission denied
  if (status === 401 || status === 403 || message.includes('API_KEY_INVALID') || message.includes('API key not valid')) {
    return new AIAuthenticationError(`Authentication failed: ${message}`);
  }

  // 429 Quota or rate limit exceeded
  if (status === 429 || message.includes('RESOURCE_EXHAUSTED') || message.includes('quota') || message.includes('rate limit')) {
    return new AIRateLimitError(`Rate limit exceeded for model "${modelId}": ${message}`);
  }

  // 503 / 500 / Unavailable
  if (status === 503 || status === 500 || message.includes('UNAVAILABLE') || message.includes('high demand')) {
    return new AIModelUnavailableError(modelId, `Model "${modelId}" is temporarily unavailable: ${message}`);
  }

  if (message.includes('deadline exceeded') || message.includes('timed out')) {
    return new AITimeoutError(`Request timed out for model "${modelId}": ${message}`);
  }

  return new AIBaseError(message, 'AI_CALL_FAILED', status, false);
}

/**
 * Runs a promise with an explicit timeout so hanging API calls cannot stall Cloud Functions.
 */
async function runWithTimeout<T>(
  promise: Promise<T>,
  timeoutMs: number,
  modelId: string
): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const timeoutPromise = new Promise<never>((_, reject) => {
    timer = setTimeout(() => {
      reject(new AITimeoutError(`Request timed out after ${timeoutMs}ms for model "${modelId}".`));
    }, timeoutMs);
  });
  try {
    return await Promise.race([promise, timeoutPromise]);
  } finally {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
  }
}

/**
 * Returns the deduplicated Gemini Flash fallback chain so 429/503 spikes on the
 * primary model fail over cleanly to operational Flash-Lite models.
 */
export function getModelFallbackChain(primaryModelId?: string): string[] {
  const config = getAIConfig();
  const candidates = [
    primaryModelId || config.defaultModel,
    config.fallbackModel,
    'gemini-3.5-flash-lite',
    'gemini-3.1-flash-lite',
  ].filter((m): m is string => typeof m === 'string' && m.trim().length > 0);
  return Array.from(new Set(candidates));
}

/**
 * Executes a Gemini API call with exponential backoff and timeout handling.
 */
export async function executeWithRetry<T>(
  modelId: string,
  operation: (client: GoogleGenAI) => Promise<T>,
  maxRetries: number = 3,
  initialBackoffMs: number = 1000,
  timeoutMs?: number
): Promise<T> {
  const client = getGeminiClient();
  const effectiveTimeoutMs = timeoutMs ?? getAIConfig().requestTimeoutMs ?? 30000;
  let attempt = 0;

  while (attempt < maxRetries) {
    try {
      return await runWithTimeout(operation(client), effectiveTimeoutMs, modelId);
    } catch (err: any) {
      attempt++;
      const normalizedError = normalizeApiError(err, modelId);

      // Only retry if marked retryable and attempts remain
      if (normalizedError.retryable && attempt < maxRetries) {
        const backoffMs = initialBackoffMs * Math.pow(2, attempt - 1) + Math.random() * 200;
        console.warn(
          `[AI Retry] Attempt ${attempt} failed for model "${modelId}" (${normalizedError.code}). Retrying in ${Math.round(backoffMs)}ms...`
        );
        await sleep(backoffMs);
      } else {
        throw normalizedError;
      }
    }
  }

  throw new AIBaseError(`Operation failed after ${maxRetries} attempts for model "${modelId}".`, 'AI_RETRIES_EXHAUSTED');
}

/**
 * Executes a Gemini API operation across an ordered fallback chain of models.
 * On 429 (quota exhausted), 503 (high demand), or timeout, fails over quickly to
 * the next available model instead of burning slow retries against an exhausted quota.
 */
export async function executeWithModelFallback<T>(
  primaryModelId: string | undefined,
  operation: (client: GoogleGenAI, activeModelId: string) => Promise<T>,
  options?: {
    fallbackModels?: string[];
    timeoutMs?: number;
    maxRetriesPerModel?: number;
  }
): Promise<{ result: T; modelUsed: string }> {
  const chain = options?.fallbackModels?.length
    ? Array.from(new Set([primaryModelId || getAIConfig().defaultModel, ...options.fallbackModels]))
    : getModelFallbackChain(primaryModelId);
  const timeoutMs = options?.timeoutMs ?? 25000;
  const maxRetriesPerModel = options?.maxRetriesPerModel ?? 1;

  let lastError: unknown;
  for (const activeModel of chain) {
    try {
      const result = await executeWithRetry(
        activeModel,
        (client) => operation(client, activeModel),
        maxRetriesPerModel,
        600,
        timeoutMs
      );
      return { result, modelUsed: activeModel };
    } catch (err: any) {
      lastError = err;
      const normalized = err instanceof AIBaseError ? err : normalizeApiError(err, activeModel);
      // Auth errors will fail on every model — surface immediately
      if (normalized instanceof AIAuthenticationError) {
        throw normalized;
      }
      console.warn(
        `[AI Fallback] Model "${activeModel}" failed (${normalized.code}). Failing over to next model...`
      );
    }
  }

  throw lastError instanceof Error
    ? lastError
    : new AIBaseError('All configured Gemini models failed.', 'AI_FALLBACK_EXHAUSTED');
}

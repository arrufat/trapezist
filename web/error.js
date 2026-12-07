// What trapezist's calls fail with, on both sides of the worker

/** tpz_status names, by value */
export const statuses = [
    'ok',
    'needs_password',
    'open_failed',
    'out_of_memory',
    'out_of_range',
    'render_failed',
    'save_failed',
    'invalid_argument',
    'edit_failed',
    'read_failed',
    'not_pdf',
];

export class TrapezistError extends Error {
    /** status: one of `statuses`; message: MuPDF's, when it gave one */
    constructor(status, message) {
        super(message || status);
        this.name = 'TrapezistError';
        this.status = status;
    }
}

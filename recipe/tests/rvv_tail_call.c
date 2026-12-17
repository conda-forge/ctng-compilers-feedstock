#include <riscv_vector.h>

void clobber(void);
void last(void *);

/* v is live across a call, so it is saved in a vlenb-sized stack slot.
   Restoring the stack must not overwrite the address of the tail call. */
void f(float *p, void *arg)
{
    size_t vl = __riscv_vsetvlmax_e32m4();
    vfloat32m4_t v = __riscv_vle32_v_f32m4(p, vl);
    clobber();
    __riscv_vse32_v_f32m4(p, v, vl);
    last(arg);
}

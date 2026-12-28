## Summary

<!-- Briefly describe the change and why it is needed. -->

## Type of Change

- [ ] Terraform infrastructure (`terraform/`)
- [ ] Kubernetes base / overlays / components (`k8s/`)
- [ ] Scripts or CI (`scripts/`, `.github/`)
- [ ] Benchmarks or documentation (`benchmarks/`, `docs/`, `README.md`)

## Checklist

- [ ] `bash scripts/validate.sh` passes locally
- [ ] Mandatory T4 / AKS safety flags preserved (`--dtype=float16`, `--enforce-eager`, `--attention-backend=TRITON_ATTN`, `enableServiceLinks: false`, `strategy: Recreate`)
- [ ] No secrets, tokens, `.tfvars`, or `*.tfstate` files included
- [ ] Docs/benchmark tables updated with **measured** values only (clearly labeled AKS vs. Kaggle/Colab T4)

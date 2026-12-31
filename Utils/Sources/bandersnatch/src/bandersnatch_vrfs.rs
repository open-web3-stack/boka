// Code copied and modified based on: https://github.com/davxy/bandersnatch-vrfs-spec/blob/470d836ae5c8ee9509892f90cf3eebf21ddf55c2/example/src/main.rs

use ark_serialize::{CanonicalDeserialize, CanonicalSerialize};
use ark_vrf::reexports::ark_serialize;
use ark_vrf::suites::bandersnatch;
use bandersnatch::{
    Input, Output, PcsParams, Public, RingProof, RingSetup as RingProofParams, Secret, ThinProof,
    VrfIo,
};

#[derive(CanonicalSerialize, CanonicalDeserialize)]
pub struct ThinVrfSignature {
    pub output: Output,
    proof: ThinProof,
}

#[derive(CanonicalSerialize, CanonicalDeserialize)]
pub struct RingVrfSignature {
    output: Output,
    // This contains both the Pedersen proof and actual ring proof.
    proof: RingProof,
}

pub fn ring_context(size: usize) -> Option<RingProofParams> {
    use std::collections::HashMap;
    use std::sync::OnceLock;

    static RING_CONTEXTS: OnceLock<std::sync::Mutex<HashMap<usize, Option<RingProofParams>>>> =
        OnceLock::new();

    let contexts = RING_CONTEXTS.get_or_init(|| std::sync::Mutex::new(HashMap::new()));
    let mut cache = contexts.lock().unwrap();

    if let Some(cached_params) = cache.get(&size) {
        cached_params.clone()
    } else {
        let pcs_params = ring_context_params();
        let params = RingProofParams::from_pcs_params(size, pcs_params.clone()).ok();
        cache.insert(size, params.clone());
        params
    }
}

fn ring_context_params() -> &'static PcsParams {
    use std::sync::OnceLock;
    static PARAMS: OnceLock<PcsParams> = OnceLock::new();
    PARAMS.get_or_init(|| {
        let buf: &'static [u8] = include_bytes!("../data/zcash-srs-2-11-uncompressed.bin");
        PcsParams::deserialize_uncompressed_unchecked(&mut &buf[..])
            .expect("Static params must be valid")
    })
}

// Construct VRF Input Point from arbitrary data (section 1.2)
pub fn vrf_input_point(vrf_input_data: &[u8]) -> Result<Input, ()> {
    Input::new(vrf_input_data).map_err(|_| ())
}

/// # Safety
/// Each non-null pointer must remain a valid public key while iterating.
pub unsafe fn ring_members(ring: &[*const Public]) -> impl Iterator<Item = Public> + '_ {
    ring.iter()
        .map(|pk| unsafe { pk.as_ref().copied().unwrap_or_else(Public::padding) })
}

/// Anonymous VRF signature.
///
/// Used for tickets submission.
pub fn ring_vrf_sign(
    secret: &Secret,
    ring: &[*const Public],
    prover_idx: usize,
    ctx: &RingProofParams,
    vrf_input_data: &[u8],
    aux_data: &[u8],
    out_buf: &mut [u8],
) -> Result<(), ()> {
    let io = secret.vrf_io(vrf_input_point(vrf_input_data)?);
    let prover_key = ctx
        .prover_key(unsafe { ring_members(ring) })
        .map_err(|_| ())?;
    let prover = ctx.ring_context().ring_prover(prover_key, prover_idx);
    let proof = secret.prove_ring(io, aux_data, &prover);
    let signature = RingVrfSignature {
        output: io.output,
        proof,
    };
    signature.serialize_compressed(out_buf).map_err(|_| ())
}

/// Non-Anonymous VRF signature.
///
/// Used for ticket claiming during block production.
/// Not used with Safrole test vectors.
pub fn thin_vrf_sign(
    secret: &Secret,
    vrf_input_data: &[u8],
    aux_data: &[u8],
    out_buf: &mut [u8],
) -> Result<(), ()> {
    let io = secret.vrf_io(vrf_input_point(vrf_input_data)?);
    let proof = secret.prove_thin(io, aux_data);
    let signature = ThinVrfSignature {
        output: io.output,
        proof,
    };
    signature.serialize_compressed(out_buf).map_err(|_| ())
}

/// cbindgen:ignore
pub type RingCommitment = ark_vrf::ring::RingCommitment<bandersnatch::BandersnatchSha512Ell2>;

/// Anonymous VRF signature verification.
///
/// Used for tickets verification.
///
/// On success returns the VRF output hash.
pub fn ring_vrf_verify(
    ctx: &RingProofParams,
    commitment: &RingCommitment,
    vrf_input_data: &[u8],
    aux_data: &[u8],
    signature: &[u8],
    out_buf: &mut [u8],
) -> Result<(), ()> {
    let signature = RingVrfSignature::deserialize_compressed(signature).map_err(|_| ())?;

    let input = vrf_input_point(vrf_input_data)?;
    let output = signature.output;

    // The verifier key is reconstructed from the commitment and the constant
    // verifier key component of the SRS in order to verify some proof.
    // As an alternative we can construct the verifier key using the
    // RingProofParams::verifier_key() method, but is more expensive.
    // In other words, we prefer computing the commitment once, when the keyset changes.
    let verifier_key = ctx.verifier_key_from_commitment(commitment.clone());
    let verifier = ctx.ring_context().ring_verifier(verifier_key);
    signature
        .proof
        .verify(VrfIo { input, output }, aux_data, &verifier)
        .map_err(|_| ())?;
    out_buf.copy_from_slice(&output.hash::<32>());
    Ok(())
}

/// Non-Anonymous VRF signature verification.
///
/// Used for ticket claim verification during block import.
/// Not used with Safrole test vectors.
///
/// On success returns the VRF output hash.
pub fn thin_vrf_verify(
    public: &Public,
    vrf_input_data: &[u8],
    aux_data: &[u8],
    signature: &[u8],
    out_buf: &mut [u8],
) -> Result<(), ()> {
    let signature = ThinVrfSignature::deserialize_compressed(signature).map_err(|_| ())?;

    let input = vrf_input_point(vrf_input_data)?;
    let output = signature.output;

    public
        .verify_thin(VrfIo { input, output }, aux_data, &signature.proof)
        .map_err(|_| ())?;
    out_buf.copy_from_slice(&output.hash::<32>());
    Ok(())
}

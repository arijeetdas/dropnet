fn main() {
    #[cfg(windows)]
    {
        let mut res = winres::WindowsResource::new();
        res.set_icon("../../windows/runner/resources/app_icon.ico");
        res.set("ProductName", "DropNet Installer");
        res.set("FileDescription", "DropNet Installer");
        res.set("CompanyName", "Arijeet Das");
        res.set("LegalCopyright", "Copyright (C) 2026 Arijeet Das");
        res.compile().expect("failed to compile Windows resources for DropNet-Setup");
    }
}
